# Shared pieces for the kit's Ruby tools. Stdlib only, Ruby 2.6 compatible.
#
# Every tool runs with the game's root as the working directory:
#   /usr/bin/ruby lib/amber_game_kit/tooling/<tool>.rb [options]
# and from the kit root for the kit's own sample game:
#   /usr/bin/ruby tooling/<tool>.rb --game-root sample_game [options]
require "digest"
require "json"
require "open3"
require "yaml"

module AmberGameKit
  module Tooling
    KIT_ROOT = File.expand_path("..", __dir__)
    TOOLING_DIR = __dir__
    PUBLIC_USER_AGENT = "AgentC-Consulting-research/1.0 (+https://agentc.consulting; agent_c@agentc.consulting)".freeze

    # A tool stopped on purpose; the message says why. CLIs print it and exit 1.
    class Refusal < StandardError; end

    # Removes `--game-root DIR` from argv and answers the game root (the
    # working directory when the option is absent).
    def self.take_game_root(list_of_arguments)
      index = list_of_arguments.index("--game-root")
      return Dir.pwd unless index
      value = list_of_arguments[index + 1] or raise Refusal, "--game-root needs a directory"
      list_of_arguments.slice!(index, 2)
      File.expand_path(value)
    end

    # Removes `--name VALUE` from argv and answers VALUE (or the default).
    def self.take_option(list_of_arguments, name, default = nil)
      index = list_of_arguments.index(name)
      return default unless index
      value = list_of_arguments[index + 1] or raise Refusal, "#{name} needs a value"
      list_of_arguments.slice!(index, 2)
      value
    end

    # Removes a bare `--flag` from argv and answers whether it was there.
    def self.take_flag?(list_of_arguments, name)
      !list_of_arguments.delete(name).nil?
    end

    # Runs a tool body, turning a Refusal into a printed reason and exit 1.
    def self.run_command_line
      yield
    rescue Refusal => refusal
      warn("refused: #{refusal.message}")
      exit(1)
    end

    def self.read_json(path)
      JSON.parse(File.read(path))
    rescue Errno::ENOENT
      raise Refusal, "missing #{path}"
    rescue JSON::ParserError => error
      raise Refusal, "#{path} is not valid JSON: #{error.message[0, 200]}"
    end

    def self.toolchain_lock(kit_root = KIT_ROOT)
      read_json(File.join(kit_root, "toolchain.lock.json"))
    end

    # ~/.amber_game_kit/toolchain/<version>/ from the lock.
    def self.default_toolchain_dir(lock)
      File.join(File.expand_path(lock.fetch("toolchain_home")), lock.fetch("toolchain_version"))
    end

    # sha256 over a directory tree: every file's path relative to the root and
    # the sha256 of its bytes, one line each in sorted path order, hashed
    # again. Paths in list_of_skipped_names (relative) are left out.
    def self.tree_sha256(root, list_of_skipped_names = [])
      list_of_lines = Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).sort.map do |path|
        next unless File.file?(path)
        relative = path.sub("#{root}/", "")
        next if list_of_skipped_names.include?(relative)
        "#{relative}\0#{Digest::SHA256.file(path).hexdigest}\n"
      end
      Digest::SHA256.hexdigest(list_of_lines.compact.join)
    end

    # The amber_game_kit commit a shard.lock pins, or nil when it pins none.
    # shards writes `version: 0.1.0+git.commit.<sha>`; a `commit:` key is
    # read too.
    def self.locked_kit_commit(shard_lock_path)
      return nil unless File.exist?(shard_lock_path)
      entry = (YAML.safe_load(File.read(shard_lock_path)) || {}).fetch("shards", {}).fetch("amber_game_kit", nil)
      return nil unless entry
      entry["commit"] || entry["version"].to_s[/git\.commit\.([0-9a-f]{7,40})/, 1]
    end

    # The amber commit a relay/shard.lock pins, or nil.
    def self.locked_amber_commit(shard_lock_path)
      return nil unless File.exist?(shard_lock_path)
      entry = (YAML.safe_load(File.read(shard_lock_path)) || {}).fetch("shards", {}).fetch("amber", nil)
      return nil unless entry
      entry["commit"] || entry["version"].to_s[/git\.commit\.([0-9a-f]{7,40})/, 1]
    end

    # The Amber version a relay/shard.lock names ("2.0.0-beta.20" from
    # "2.0.0-beta.20+git.commit.<sha>"), or nil.
    def self.locked_amber_version(shard_lock_path)
      return nil unless File.exist?(shard_lock_path)
      entry = (YAML.safe_load(File.read(shard_lock_path)) || {}).fetch("shards", {}).fetch("amber", nil)
      return nil unless entry
      entry["version"].to_s[/\A[^+]+/]
    end

    # Orders two Amber versions such as "2.0.0-beta.19" and "2.0.0": -1, 0 or
    # 1, or nil when either is not in that form. A release sorts after its betas.
    def self.compare_amber_versions(left, right)
      list_of_keys = [left, right].map do |version|
        match = version.to_s.match(/\A(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+))?\z/)
        match && [match[1].to_i, match[2].to_i, match[3].to_i, match[4] ? match[4].to_i : Float::INFINITY]
      end
      return nil if list_of_keys.include?(nil)
      list_of_keys[0] <=> list_of_keys[1]
    end

    # The kit commit a game pins, which deploy.rb holds web/kit to: the game's root shard.lock pin; else
    # the HEAD of a kit checkout that is its own git repository (the kit's
    # own sample game); else, for a kit minecart installed into a lib/ folder
    # (no .git there, so git would answer the enclosing repository's HEAD),
    # the pin in the shard.lock beside that lib/ folder.
    def self.kit_commit_for(game_root, kit_root = KIT_ROOT)
      locked_kit_commit(File.join(game_root, "shard.lock")) || built_kit_commit(kit_root)
    end

    # The commit of the kit a tool runs from, which is the kit it builds
    # with: a kit checkout's own HEAD, or, when minecart installed the kit
    # in a game's lib/ (no .git), the commit the shard.lock beside that
    # lib/ pins. Nil when neither names one. Receipts record it as
    # kit_commit, with the game's pin beside it as kit_commit_pinned.
    def self.built_kit_commit(kit_root = KIT_ROOT)
      return git_head(kit_root) if File.exist?(File.join(kit_root, ".git"))
      locked_kit_commit(File.join(File.dirname(File.dirname(File.expand_path(kit_root))), "shard.lock"))
    end

    # What a receipt names: kit_commit, the kit the tool runs from and builds
    # with (built_kit_commit), and kit_commit_pinned, the game's shard.lock
    # pin (nil when it pins none, as the kit's own sample game does).
    def self.kit_commits_for_receipt(game_root, kit_root = KIT_ROOT)
      { "kit_commit" => built_kit_commit(kit_root), "kit_commit_pinned" => locked_kit_commit(File.join(game_root, "shard.lock")) }
    end

    def self.git_head(directory)
      head, status = Open3.capture2("git", "-C", directory, "rev-parse", "HEAD", err: File::NULL)
      status.success? ? head.strip : nil
    end

    def self.git_dirty?(directory)
      out, status = Open3.capture2("git", "-C", directory, "status", "--porcelain", "--untracked-files=no", err: File::NULL)
      status.success? && !out.strip.empty?
    end

    # Nearest-rank percentile of a list of numbers (nil for an empty list).
    def self.percentile(list_of_values, fraction)
      sorted = list_of_values.compact.sort
      return nil if sorted.empty?
      sorted[[(fraction * sorted.size).ceil - 1, 0].max]
    end

    # The PATH every wasm build runs with: the toolchain's binaryen (wasm-opt)
    # first, then the WASI SDK's bin (wasm-ld), so crystal-alpha's bare
    # `wasm-opt` and `wasm-ld` are the pinned ones and never a Homebrew copy.
    def self.build_path(toolchain_dir, env_path)
      list_of_pinned_bins = [File.join(toolchain_dir, "binaryen", "bin"), File.join(toolchain_dir, "wasi-sdk", "bin")].select { |bin| File.directory?(bin) }
      (list_of_pinned_bins + [env_path]).join(File::PATH_SEPARATOR)
    end

    # The environment a wasm build gets from a toolchain directory.
    def self.wasm_build_env(toolchain_dir, env_path = ENV["PATH"])
      {
        "WASI_SDK_PATH" => File.join(toolchain_dir, "wasi-sdk"),
        "CRYSTAL_LIBRARY_PATH" => File.join(toolchain_dir, "wasm32-wasi-libs"),
        "PATH" => build_path(toolchain_dir, env_path),
      }
    end

    # config/tooling.json: how the kit tools build, serve and play a game.
    #   { "game": "my_game", "url": "http://127.0.0.1:4232/my_game/",
    #     "serve_command": ["build/relay"], "wasm_entry": "src/my_game_wasm.cr",
    #     "wasm": "web/wasm/my_game.wasm",
    #     "list_of_after_wasm_build_commands": [["crystal-alpha", "run", "tooling/export_data.cr"]],
    #     "list_of_playtest_steps": ["tooling/playtest_steps.rb"], "soak_bot": "tooling/soak_bot.rb" }
    # A missing file answers an empty hash (each tool then needs its options).
    def self.game_tooling_config(game_root)
      path = File.join(game_root, "config", "tooling.json")
      File.exist?(path) ? read_json(path) : {}
    end
  end
end

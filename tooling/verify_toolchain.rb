#!/usr/bin/ruby
# Checks every pinned tool against toolchain.lock.json and stops on the first
# run with any mismatch. Every build, playtest, soak, deploy and CI job runs it first.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/verify_toolchain.rb [--toolchain-dir DIR] [--game-root DIR]
#
# Checks:
# - crystal-alpha comes from the pinned agent-crystal formula at the pinned
#   version, the tap is checked out at the locked tap_commit, the tap's
#   bottle sha256 for this platform matches the lock, and
#   `crystal-alpha --version` prints the pinned line.
# - minecart (shards-alpha) comes from amberframework/homebrew-amber_cli at
#   the pinned version and bottle sha256; a shards-alpha from the conflicting
#   crimson-knight/homebrew-tap formula is refused.
# - wasm-opt: the first wasm-opt on the PATH build_wasm.rb uses (the
#   toolchain's binaryen/bin first) is the toolchain's own when it has one,
#   and prints the pinned version.
# - wasm-ld: the first wasm-ld on the build PATH is the WASI SDK's own.
# - the WASI SDK and wasm32 library trees exist in the toolchain directory,
#   and a fetched toolchain's receipt names the locked sha256s.
# - Ruby is the pinned interpreter: macOS /usr/bin/ruby here and on the CI
#   runner (ruby.ci_path), at a version the lock names.
# - the game's relay/shard.lock pins a supported Amber commit.
#
# --toolchain-dir points at another tree (this laptop's ~/.agentc-wasm), which
# has no fetch receipt; the run says so.
require_relative "kit_tooling"
require "rbconfig"

module AmberGameKit
  module Tooling
    # The real machine: runs commands and reads Homebrew. Specs pass a fake.
    class ToolchainOnThisMachine
      # Answers [output, success?].
      def run(list_of_words, env = {})
        output, status = Open3.capture2e(env, *list_of_words)
        [output, status.success?]
      rescue SystemCallError => error
        [error.message, false]
      end

      # Answers the absolute path of name on path_string, following links, or nil.
      def resolve(name, path_string)
        path_string.to_s.split(File::PATH_SEPARATOR).each do |directory|
          candidate = File.join(directory, name)
          return File.realpath(candidate) if File.file?(candidate) && File.executable?(candidate)
        end
        nil
      end

      # Homebrew's formula JSON for name, or nil.
      def brew_formula(name)
        output, is_ok = run(["brew", "info", "--json=v2", name])
        return nil unless is_ok
        (JSON.parse(output)["formulae"] || []).first
      rescue JSON::ParserError
        nil
      end

      # The commit a tapped Homebrew repository is checked out at, or nil.
      def tap_head(tap_name)
        repository, is_ok = run(["brew", "--repo", tap_name])
        return nil unless is_ok
        head, is_head_ok = run(["git", "-C", repository.strip, "rev-parse", "HEAD"])
        is_head_ok ? head.strip : nil
      end

      def install_receipt(cellar_version_dir)
        path = File.join(cellar_version_dir, "INSTALL_RECEIPT.json")
        File.exist?(path) ? JSON.parse(File.read(path)) : nil
      end

      def directory?(path)
        File.directory?(path)
      end

      def read_file(path)
        File.exist?(path) ? File.read(path) : nil
      end

      def ruby_description
        RUBY_DESCRIPTION
      end

      def ruby_path
        File.join(RbConfig::CONFIG["bindir"], RbConfig::CONFIG["ruby_install_name"])
      end

      def bottle_platform
        os_version = run(["sw_vers", "-productVersion"]).first.to_i
        names = { 26 => "tahoe", 15 => "sequoia", 14 => "sonoma" }
        arch = RbConfig::CONFIG["host_cpu"].start_with?("arm", "aarch64") ? "arm64" : "x86_64"
        RbConfig::CONFIG["host_os"].include?("darwin") ? "#{arch}_#{names.fetch(os_version, os_version.to_s)}" : "#{arch}_linux"
      end

      def env_path
        ENV["PATH"]
      end
    end

    # Holds the machine to the lock; perform raises Refusal listing every problem.
    class VerifyPinnedToolchain
      attr_reader :list_of_problems, :list_of_notes, :list_of_passes

      def initialize(lock:, machine:, toolchain_dir:, game_root:, is_override_dir: false)
        @lock = lock
        @machine = machine
        @toolchain_dir = toolchain_dir
        @game_root = game_root
        @is_override_dir = is_override_dir
      end

      def perform
        @list_of_problems = []
        @list_of_notes = []
        @list_of_passes = []
        check_crystal_alpha
        check_minecart
        check_wasm_opt
        check_wasm_ld
        check_toolchain_trees
        check_ruby
        check_amber_commit
        raise Refusal, "toolchain does not match toolchain.lock.json:\n  " + @list_of_problems.join("\n  ") if @list_of_problems.any?
        self
      end

      private

      def problem(text)
        @list_of_problems << text
      end

      def pass(text)
        @list_of_passes << text
      end

      # Shared by crystal-alpha and minecart: the formula pinned in the lock,
      # installed from that tap at that version, its bottle sha256 for this
      # platform, and the version line.
      def check_formula(command_name, pin)
        formula_name = pin.fetch("formula").split("/").last
        path = @machine.resolve(command_name, @machine.env_path)
        return problem("#{command_name} is not on PATH") unless path
        cellar_dir = path[%r{\A(.*/Cellar/#{Regexp.escape(formula_name)}/[^/]+)/}, 1]
        installed_version = cellar_dir && File.basename(cellar_dir).sub(/_\d+\z/, "")
        if installed_version != pin.fetch("version")
          problem("#{command_name} resolves to #{path}, not the #{pin["formula"]} #{pin["version"]} keg")
        end
        receipt = cellar_dir && @machine.install_receipt(cellar_dir)
        expected_tap = pin["formula"].split("/")[0, 2].join("/")
        if receipt && receipt.dig("source", "tap") != expected_tap
          problem("#{command_name} was installed from #{receipt.dig("source", "tap").inspect}, not #{expected_tap}")
        end
        if (tap_commit = pin["tap_commit"])
          head = @machine.tap_head(expected_tap)
          problem("the #{expected_tap} tap is at #{head.inspect}, lock says #{tap_commit}") unless head == tap_commit
        end
        formula = @machine.brew_formula(pin["formula"])
        platform = @machine.bottle_platform
        locked_sha = pin.fetch("bottle_sha256", {})[platform]
        if formula.nil?
          problem("Homebrew has no formula #{pin["formula"]}")
        elsif locked_sha.nil?
          problem("toolchain.lock.json has no #{command_name} bottle sha256 for #{platform}")
        else
          tap_sha = formula.dig("bottle", "stable", "files", platform, "sha256")
          problem("#{pin["formula"]} bottle sha256 for #{platform} is #{tap_sha.inspect}, lock says #{locked_sha}") unless tap_sha == locked_sha
          tap_version = formula.dig("versions", "stable")
          problem("#{pin["formula"]} tap version is #{tap_version}, lock says #{pin["version"]}") unless tap_version == pin["version"]
        end
        output, is_ok = @machine.run([path, "--version"])
        first_line = output.to_s.lines.first.to_s.strip
        problem("#{command_name} --version printed #{first_line.inspect}, lock says #{pin["version_line"].inspect}") unless is_ok && first_line == pin["version_line"]
        pass("#{command_name} #{pin["version"]} (#{path})") if @list_of_problems.none? { |text| text.include?(command_name) || text.include?(pin["formula"]) }
      end

      def check_crystal_alpha
        check_formula("crystal-alpha", @lock.fetch("crystal_alpha"))
      end

      def check_minecart
        pin = @lock.fetch("minecart")
        check_formula("minecart", pin)
        refused_name = pin.fetch("refused_formula").split("/").last
        shards_path = @machine.resolve("shards-alpha", @machine.env_path)
        if shards_path && shards_path.include?("/Cellar/#{refused_name}/")
          problem("shards-alpha resolves to #{shards_path}, the refused #{pin["refused_formula"]} formula; uninstall it and use minecart's shards-alpha")
        elsif shards_path && !shards_path.include?("/Cellar/minecart/")
          problem("shards-alpha resolves to #{shards_path}, which is not minecart's")
        end
      end

      def check_wasm_opt
        path_string = Tooling.build_path(@toolchain_dir, @machine.env_path)
        resolved = @machine.resolve("wasm-opt", path_string)
        return problem("wasm-opt is not on the build PATH") unless resolved
        own = File.join(@toolchain_dir, "binaryen", "bin", "wasm-opt")
        if @machine.directory?(File.join(@toolchain_dir, "binaryen", "bin")) && resolved != (File.realpath(own) rescue own)
          problem("the first wasm-opt on the build PATH is #{resolved}, not the toolchain's #{own}")
        end
        output, is_ok = @machine.run([resolved, "--version"])
        first_line = output.to_s.lines.first.to_s.strip
        expected = @lock.fetch("wasm_opt").fetch("list_of_version_lines")
        if is_ok && expected.include?(first_line)
          pass("#{first_line} (#{resolved})")
        else
          problem("#{resolved} --version printed #{first_line.inspect}, lock says #{expected.inspect}")
        end
      end

      # crystal-alpha links wasm32 with bare `wasm-ld`: it must be the WASI
      # SDK's own LLD (pinned by the SDK tarball's sha256), never another copy.
      def check_wasm_ld
        own = File.join(@toolchain_dir, "wasi-sdk", "bin", "wasm-ld")
        resolved = @machine.resolve("wasm-ld", Tooling.build_path(@toolchain_dir, @machine.env_path))
        own_real = File.exist?(own) ? File.realpath(own) : own
        if resolved && resolved == own_real
          pass("wasm-ld (#{resolved})")
        else
          problem("the first wasm-ld on the build PATH is #{resolved.inspect}, not the WASI SDK's #{own}")
        end
      end

      def check_toolchain_trees
        receipt_text = @machine.read_file(File.join(@toolchain_dir, "toolchain_receipt.json"))
        receipt = receipt_text ? (JSON.parse(receipt_text) rescue {}) : nil
        @lock.fetch("list_of_archives").each do |archive|
          next if archive["name"] == "binaryen" && !@machine.directory?(File.join(@toolchain_dir, "binaryen"))
          tree = File.join(@toolchain_dir, archive.fetch("install_as"))
          next problem("#{archive["name"]} is missing: #{tree} (run fetch_wasm_toolchain.rb)") unless @machine.directory?(tree)
          if receipt
            fetched_sha = receipt.dig("sha256_by_name", archive["name"])
            fetched_sha == archive["sha256"] ? pass("#{archive["name"]} #{archive["version"]} sha256 #{fetched_sha[0, 12]}...") : problem("#{tree} was fetched with sha256 #{fetched_sha.inspect}, lock says #{archive["sha256"]}")
          elsif @is_override_dir
            @list_of_notes << "#{archive["name"]}: #{tree} is a local tree given with --toolchain-dir; it has no fetch receipt"
          else
            problem("#{@toolchain_dir} has no toolchain_receipt.json (run fetch_wasm_toolchain.rb)")
          end
        end
      end

      def check_ruby
        pin = @lock.fetch("ruby")
        description = @machine.ruby_description
        path = @machine.ruby_path
        list_of_paths = [pin["local_path"], pin["ci_path"]].compact.uniq
        is_pinned_path = list_of_paths.include?(path) || (!pin["local_install_prefix"].to_s.empty? && path.start_with?(pin["local_install_prefix"]))
        return problem("Ruby is #{path} (#{description}), not #{list_of_paths.join(" or ")}") unless is_pinned_path
        list_of_version_prefixes = [pin["local_version_prefix"], pin["ci_version_prefix"]].compact.uniq
        if list_of_version_prefixes.any? { |prefix| description.start_with?(prefix) }
          pass(description)
        else
          problem("#{path} is #{description}, lock says #{list_of_version_prefixes.join(" or ")}")
        end
      end

      def check_amber_commit
        relay_lock = File.join(@game_root, "relay", "shard.lock")
        return @list_of_notes << "no relay/shard.lock in #{@game_root}; Amber pin not checked" unless File.exist?(relay_lock)
        commit = Tooling.locked_amber_commit(relay_lock)
        list = @lock.fetch("list_of_supported_amber_commits")
        list.include?(commit) ? pass("Amber #{commit}") : problem("relay/shard.lock pins Amber #{commit.inspect}, supported: #{list.join(", ")}")
      end
    end

    # Command line: answers the toolchain directory to build with.
    def self.verify_toolchain_from(list_of_arguments, machine: ToolchainOnThisMachine.new, kit_root: KIT_ROOT, output: $stdout)
      arguments = list_of_arguments.dup
      game_root = take_game_root(arguments)
      lock = toolchain_lock(kit_root)
      override = take_option(arguments, "--toolchain-dir")
      toolchain_dir = override ? File.expand_path(override) : default_toolchain_dir(lock)
      verify = VerifyPinnedToolchain.new(lock: lock, machine: machine, toolchain_dir: toolchain_dir, game_root: game_root, is_override_dir: !override.nil?)
      begin
        verify.perform
      ensure
        (verify.list_of_passes || []).each { |line| output.puts("PASS  #{line}") }
        (verify.list_of_notes || []).each { |line| output.puts("NOTE  #{line}") }
      end
      output.puts("toolchain verified (#{toolchain_dir})")
      toolchain_dir
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line { AmberGameKit::Tooling.verify_toolchain_from(ARGV) }
end

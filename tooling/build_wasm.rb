#!/usr/bin/ruby
# Builds a game's rules (src/<game>_wasm.cr) into web/wasm/<game>.wasm.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/build_wasm.rb [--toolchain-dir DIR] [--entry FILE] [--out FILE]
#
# Lean recipe: crystal-alpha targeting wasm32-wasi with -Dwithout_mt (the
# single-threaded event loop), -Dwithout_iconv and -Dwithout_openssl,
# --release, and each exported function named to the linker.
#
# Steps:
# 1. verify_toolchain.rb's checks; any mismatch stops the build.
# 2. The export list: a `crystal-alpha build --no-codegen` pass for wasm32,
#    whose bridge macros write build/export_names.txt; then one --export=
#    link flag per line.
# 3. The wasm build, with WASI_SDK_PATH and CRYSTAL_LIBRARY_PATH taken only from
#    the toolchain directory (~/.amber_game_kit/toolchain/<version>/ that
#    fetch_wasm_toolchain.rb fills, or --toolchain-dir), and the toolchain's
#    binaryen first on PATH (crystal-alpha runs bare `wasm-opt`).
# 4. The --spill-pointers guard: the wasm32 collector finds live pointers only
#    when wasm-opt spills them to linear memory. A compiler without that pass
#    builds a game that traps after a few minutes of play, so the build stops
#    unless the verbose wasm-opt line carries --spill-pointers. A failed or
#    refused build deletes its output, so no stale wasm is ever deployed.
# 5. The game's after-build commands (config/tooling.json
#    list_of_after_wasm_build_commands, such as a data export).
require_relative "kit_tooling"
require_relative "verify_toolchain"
require "fileutils"


module AmberGameKit
  module Tooling
    # Answers the export names of a game's wasm entry. A first
    # `crystal-alpha build --no-codegen` pass for wasm32 runs the bridge
    # macros, which write build/export_names.txt (one name per line) through
    # {% system %}. A stale list is deleted first, so a pass that writes
    # nothing stops the build. (A native host program printing the constant
    # segfaults, so the kit never builds one.)
    class ReadExportNames
      def initialize(game_root:, entry:, env:, runner:)
        @game_root = game_root
        @entry = entry
        @env = env
        @runner = runner
      end

      def perform
        File.delete(export_file) if File.exist?(export_file)
        FileUtils.mkdir_p(File.dirname(export_file))
        pass_output, is_ok = @runner.call(@env, ["crystal-alpha", "build", "--no-codegen", @entry, "--target", "wasm32-wasi",
                                                 "-Dwithout_iconv", "-Dwithout_openssl", "-Dwithout_mt"])
        raise Refusal, "the export-list pass (crystal-alpha build --no-codegen) failed:\n#{pass_output.to_s[-2000..-1] || pass_output}" unless is_ok
        list = File.exist?(export_file) ? File.readlines(export_file).map(&:strip).reject(&:empty?) : []
        raise Refusal, "no export names: the --no-codegen pass wrote no #{export_file}" if list.empty?
        list
      end

      private

      def export_file
        File.join(@game_root, "build", "export_names.txt")
      end
    end

    # Answers whether a verbose crystal-alpha build ran wasm-opt with --spill-pointers.
    def self.spill_pointers_in?(build_output)
      spill_line = build_output.lines.find { |line| line.include?("wasm-opt") && line.include?("--asyncify") }
      !spill_line.nil? && spill_line.include?("--spill-pointers")
    end

    # Builds the wasm and holds it to the spill-pointers guard.
    class BuildWasmWithSpillGuard
      attr_reader :list_of_export_names

      # runner: ->(env, list_of_words) { [output, success?] }
      def initialize(game_root:, entry:, out:, toolchain_dir:, list_of_after_build_commands: [], runner: nil, output: $stdout, export_names: nil)
        @game_root = game_root
        @entry = entry
        @out = out
        @toolchain_dir = toolchain_dir
        @list_of_after_build_commands = list_of_after_build_commands
        @runner = runner || method(:run_command)
        @output = output
        @list_of_export_names = export_names
      end

      def perform
        raise Refusal, "missing wasm entry #{@entry}" unless File.exist?(@entry)
        env = Tooling.wasm_build_env(@toolchain_dir)
        @list_of_export_names ||= ReadExportNames.new(game_root: @game_root, entry: @entry, env: env, runner: @runner).perform
        FileUtils.mkdir_p(File.dirname(@out))
        link_flags = @list_of_export_names.map { |name| "--export=#{name}" }.join(" ")
        command = ["nice", "crystal-alpha", "build", @entry, "-o", @out, "--target", "wasm32-wasi", "-Dwithout_iconv",
                   "-Dwithout_openssl", "-Dwithout_mt", "--release", "--verbose", "--link-flags=#{link_flags}"]
        build_output, is_ok = @runner.call(env, command)
        @output.print(build_output)
        unless is_ok
          delete_output
          raise Refusal, "wasm build failed; #{@out} deleted"
        end
        unless Tooling.spill_pointers_in?(build_output)
          delete_output
          raise Refusal, "wasm build refused: this crystal-alpha runs wasm-opt without --spill-pointers (install the pinned crystal-alpha); #{@out} deleted"
        end
        @list_of_after_build_commands.each do |words|
          after_output, is_after_ok = @runner.call(env, Array(words))
          @output.print(after_output)
          raise Refusal, "after-build command failed: #{Array(words).join(" ")}" unless is_after_ok
        end
        @output.puts("wrote #{@out} (#{File.size(@out)} bytes, #{@list_of_export_names.size} exports)")
        self
      end

      private

      def delete_output
        File.delete(@out) if File.exist?(@out)
      end

      def run_command(env, list_of_words)
        output, status = Open3.capture2e(env, *list_of_words, chdir: @game_root)
        [output, status.success?]
      end
    end

    # The game's wasm entry: --entry, config/tooling.json wasm_entry, or the one src/*_wasm.cr.
    def self.wasm_entry_for(game_root, config, given)
      return File.expand_path(given, game_root) if given
      return File.join(game_root, config["wasm_entry"]) if config["wasm_entry"]
      list = Dir.glob(File.join(game_root, "src", "*_wasm.cr"))
      raise Refusal, "name the wasm entry (--entry or config/tooling.json wasm_entry); found #{list.size} src/*_wasm.cr" unless list.size == 1
      list.first
    end

    def self.wasm_out_for(game_root, config, entry, given)
      return File.expand_path(given, game_root) if given
      return File.join(game_root, config["wasm"]) if config["wasm"]
      File.join(game_root, "web", "wasm", "#{File.basename(entry, ".cr").sub(/_wasm\z/, "")}.wasm")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    toolchain_option = AmberGameKit::Tooling.take_option(arguments, "--toolchain-dir")
    verify_arguments = ["--game-root", game_root] + (toolchain_option ? ["--toolchain-dir", toolchain_option] : [])
    toolchain_dir = AmberGameKit::Tooling.verify_toolchain_from(verify_arguments)
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    entry = AmberGameKit::Tooling.wasm_entry_for(game_root, config, AmberGameKit::Tooling.take_option(arguments, "--entry"))
    out = AmberGameKit::Tooling.wasm_out_for(game_root, config, entry, AmberGameKit::Tooling.take_option(arguments, "--out"))
    AmberGameKit::Tooling::BuildWasmWithSpillGuard.new(
      game_root: game_root, entry: entry, out: out, toolchain_dir: toolchain_dir,
      list_of_after_build_commands: config.fetch("list_of_after_wasm_build_commands", [])
    ).perform
  end
end

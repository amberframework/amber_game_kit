# Builds a kit game's Mac app (reports/week-relay-2026-11-28/GK8/mac-design.md section 9).
#
# From the game's root (the kit's own sample game: --game-root sample_game, or
# run from sample_game/ as ../tooling/build_mac_app.rb):
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/build_mac_app.rb [STEP] [options]
#
# Steps:
#   build     compile the kit's native shim and the game, assemble build/mac/<Name>.app
#   sign      sign with the Developer ID of config/mac_app.json signing_identity (hardened runtime), verify
#   notarize  notarize with config/mac_app.json notary_profile, staple, assess, write the zip
#   all       the three in order (the default)
#
# The build refuses a crystal-alpha whose version line or Homebrew keg is not the
# one toolchain.lock.json pins (pkg_version), or whose compiler binary, wrapper or
# standard library differs from crystal_alpha.poured_keg_sha256, and the receipt
# records compiler_keg: the keg path, its version and those three sha256. It refuses a game
# whose lib/amber_game_kit is not this tool's own kit (CheckGameCompilesToolKit) and a
# kit checkout with uncommitted changes; the receipt records kit_commit and kit_commit_pinned.
#
# Options:
#   --unsigned        build only, and the receipt says the app is unsigned (CI, and games with no signing identity)
#   --game-root DIR   the game's root (default: the working directory)
#   --release-unplugged-controllers-at-once
#                     diagnostic: the shim releases an unplugged simulated pad at once, as before the
#                     GK8 crash fix (the A/B run of GK8 code review 2, MINOR 1); never signed or notarized
#   --address-sanitizer
#                     diagnostic: the shim and the link use AddressSanitizer; the runtime is copied into
#                     the app; never signed or notarized
#   --pool-diagnostics
#                     diagnostic: the shim checks the frame tick's autorelease pool at every step and
#                     aborts naming the step that broke it (GK8M2 pool crash); never signed or notarized
#
# Everything game-specific comes from the game's config/mac_app.json:
#   bundle_identifier, display_name, executable_name, crystal_module, version, build_number,
#   minimum_macos, category, window_scale, frames_per_second               (required)
#   entry_point (default src/<executable_name>_mac.cr), copyright, icon_file (a .icns in the game),
#   signing_identity (needed by sign), notary_profile (needed by notarize),
#   relay_timing (needed when config/deploy.json names a public_url)        (optional)
# for relay co-op, config/deploy.json (public_url, tls_port, game) and
# relay/config/environments/production.yml (max_websocket_message_bytes),
# and config/bindings.json when the game has one (docs/guide.md, "Key bindings").
# The native shim comes from the kit this tool belongs to (lib/amber_game_kit/mac/native/
# in a game, mac/native/ in the kit checkout). Every step writes into
# build/mac/BUILD_RECEIPT.json. Apple Silicon macOS only.
require "digest"
require "fileutils"
require "json"
require "open3"
require "time"
require "timeout"
require "uri"
require "yaml"
require_relative "kit_tooling"
require_relative "verify_toolchain"

module AmberGameKit
  module Tooling
    # config/mac_app.json, checked.
    class MacAppConfig
      LIST_OF_REQUIRED_KEYS = %w[bundle_identifier display_name executable_name crystal_module version build_number
                                 minimum_macos category window_scale frames_per_second].freeze
      LIST_OF_OPTIONAL_KEYS = %w[entry_point copyright icon_file signing_identity notary_profile relay_timing].freeze
      MODULE_PATTERN = /\A[A-Z][A-Za-z0-9_]*(::[A-Z][A-Za-z0-9_]*)*\z/.freeze
      EXECUTABLE_PATTERN = /\A[a-z][a-z0-9_]*\z/.freeze

      attr_reader :value_by_key

      def initialize(game_root)
        @game_root = game_root
        @value_by_key = Tooling.read_json(File.join(game_root, "config", "mac_app.json"))
      end

      def perform
        missing = LIST_OF_REQUIRED_KEYS.reject { |key| @value_by_key.key?(key) }
        raise Refusal, "config/mac_app.json lacks #{missing.join(", ")}" unless missing.empty?
        unknown = @value_by_key.keys - LIST_OF_REQUIRED_KEYS - LIST_OF_OPTIONAL_KEYS
        raise Refusal, "config/mac_app.json names #{unknown.join(", ")}, which the build does not read" unless unknown.empty?
        raise Refusal, "crystal_module #{crystal_module.inspect} is not a Crystal module path (e.g. \"SampleGame\")" unless crystal_module =~ MODULE_PATTERN
        raise Refusal, "executable_name #{executable_name.inspect} must be snake_case" unless executable_name =~ EXECUTABLE_PATTERN
        raise Refusal, "window_scale must be a number" unless @value_by_key["window_scale"].is_a?(Numeric)
        raise Refusal, "frames_per_second must be a whole number" unless @value_by_key["frames_per_second"].is_a?(Integer)
        raise Refusal, "the entry point #{entry_point} is missing" unless File.exist?(File.join(@game_root, entry_point))
        self
      end

      def fetch(key)
        @value_by_key.fetch(key)
      end

      def optional(key)
        @value_by_key[key]
      end

      def crystal_module
        fetch("crystal_module")
      end

      def executable_name
        fetch("executable_name")
      end

      def entry_point
        @value_by_key["entry_point"] || "src/#{executable_name}_mac.cr"
      end

      def minimum_macos
        fetch("minimum_macos")
      end
    end

    # config/bindings.json, checked: keys named by KeyboardEvent.code per action and direction.
    #   {"actions": {"steer": {"negative": ["ArrowLeft", "KeyA"], "positive": ["ArrowRight", "KeyD"]},
    #                "move":  {"left": [...], "right": [...], "up": [...], "down": [...]},
    #                "honk":  {"keys": ["Space", "Enter"]}}}
    # Key names are checked against AmberGameKit::Mac::MacKeyCode when the app
    # compiles (an unknown name stops the build and the message names it).
    class SharedBindings
      LIST_OF_DIRECTIONS = %w[negative positive left right up down keys].freeze
      NAME_PATTERN = /\A[A-Za-z0-9_]+\z/.freeze

      attr_reader :list_by_direction_by_action

      def self.from_game(game_root)
        path = File.join(game_root, "config", "bindings.json")
        new(File.exist?(path) ? Tooling.read_json(path) : nil, path).perform
      end

      def initialize(bindings_file_content, path = "config/bindings.json")
        @bindings_file_content = bindings_file_content
        @path = path
      end

      def perform
        @list_by_direction_by_action = {}
        return self if @bindings_file_content.nil?
        actions = @bindings_file_content.is_a?(Hash) ? @bindings_file_content["actions"] : nil
        raise Refusal, "#{@path} needs an \"actions\" object" unless actions.is_a?(Hash)
        extra = @bindings_file_content.keys - %w[actions] - @bindings_file_content.keys.select { |key| key.start_with?("note") }
        raise Refusal, "#{@path} names #{extra.join(", ")} beside \"actions\"" unless extra.empty?
        actions.each do |action, by_direction|
          raise Refusal, "#{@path}: the action name #{action.inspect} must be letters, digits and _" unless action =~ NAME_PATTERN
          raise Refusal, "#{@path}: #{action} needs an object of directions" unless by_direction.is_a?(Hash) && !by_direction.empty?
          by_direction.each do |direction, list_of_names|
            raise Refusal, "#{@path}: #{action} names the direction #{direction.inspect}; use #{LIST_OF_DIRECTIONS.join(", ")}" unless LIST_OF_DIRECTIONS.include?(direction)
            valid = list_of_names.is_a?(Array) && list_of_names.all? { |name| name.is_a?(String) && name =~ NAME_PATTERN }
            raise Refusal, "#{@path}: #{action}.#{direction} must be a list of KeyboardEvent.code names" unless valid
          end
        end
        @list_by_direction_by_action = actions
        self
      end

      def empty?
        @list_by_direction_by_action.empty?
      end
    end

    # Relay co-op settings for the Mac (GK8M2 mac-relay-design.md section 5):
    # the relay address from the game's config/deploy.json (the file the
    # deploy uses), its message limit from the relay's production settings,
    # and the pacing from config/mac_app.json relay_timing. host and base_path
    # come only from parsing public_url: deploy.json's own host is the SSH
    # target and its base_path the relay's internal one.
    class MacRelaySettings
      LIST_OF_TIMING_KEYS = %w[snapshot_every_ms input_every_ms input_keep_alive_ms wait_for_host_ms party_copy_every_ms].freeze
      # The longest text the invite QR code holds (version 10, level M, byte mode: AmberGameKit::Invite::MakeQrModules).
      LONGEST_JOIN_LINK_BYTES = 213
      JOIN_QUERY_BYTES = "?join=BCDF".bytesize

      attr_reader :public_url, :host, :base_path, :tls_port, :game_identifier, :max_message_bytes, :timing_by_key

      # nil for a game whose config/deploy.json names no public_url (no relay).
      def self.from_game(game_root, config)
        deploy_path = File.join(game_root, "config", "deploy.json")
        return nil unless File.exist?(deploy_path)
        deploy = Tooling.read_json(deploy_path)
        return nil if deploy["public_url"].nil?
        production_path = File.join(game_root, "relay", "config", "environments", "production.yml")
        raise Refusal, "#{production_path} is missing; the Mac reads the relay's max_websocket_message_bytes there" unless File.exist?(production_path)
        new(deploy, YAML.safe_load(File.read(production_path)) || {}, config.optional("relay_timing")).perform
      end

      def initialize(deploy, production, relay_timing)
        @deploy = deploy
        @production = production
        @relay_timing = relay_timing
      end

      def perform
        @public_url = @deploy.fetch("public_url").to_s
        uri = URI.parse(@public_url)
        unless uri.scheme == "https" && uri.host.to_s != "" && uri.port == 443 && uri.path.to_s.end_with?("/") && uri.query.nil?
          raise Refusal, "config/deploy.json public_url must be https://host/path/ (default port, path ending in /), not #{@public_url.inspect}"
        end
        if @public_url.bytesize + JOIN_QUERY_BYTES > LONGEST_JOIN_LINK_BYTES
          raise Refusal, "config/deploy.json public_url is #{@public_url.bytesize} bytes; with ?join=CODE it must fit the invite QR code's #{LONGEST_JOIN_LINK_BYTES}"
        end
        @host = uri.host
        @base_path = uri.path
        @tls_port = @deploy["tls_port"]
        raise Refusal, "config/deploy.json tls_port must be a whole number or null" unless @tls_port.nil? || @tls_port.is_a?(Integer)
        @game_identifier = @deploy.fetch("game").to_s
        @max_message_bytes = @production.is_a?(Hash) ? @production.dig("params", "max_websocket_message_bytes") : nil
        raise Refusal, "the relay's production.yml has no whole-number params.max_websocket_message_bytes" unless @max_message_bytes.is_a?(Integer)
        @timing_by_key = read_timing
        self
      end

      # The routes the Mac tries, in order: the TLS port first when the relay has one, then the page route.
      def list_of_routes
        page = "wss://#{@host}#{@base_path}ws"
        @tls_port ? ["wss://#{@host}:#{@tls_port}#{@base_path}ws", page] : [page]
      end

      def source
        "AmberGameKit::Mac::RelaySettings.new(public_url: #{@public_url.to_json}, host: #{@host.to_json}, " \
          "base_path: #{@base_path.to_json}, tls_port: #{@tls_port.nil? ? "nil" : @tls_port}, " \
          "game_identifier: #{@game_identifier.to_json}, max_message_bytes: #{@max_message_bytes})"
      end

      def timing_source
        "AmberGameKit::Mac::RelayTiming.new(#{LIST_OF_TIMING_KEYS.map { |key| "#{key}: #{@timing_by_key.fetch(key)}" }.join(", ")})"
      end

      private

      def read_timing
        raise Refusal, "config/mac_app.json needs relay_timing (#{LIST_OF_TIMING_KEYS.join(", ")}) for a game with a relay" unless @relay_timing.is_a?(Hash)
        missing = LIST_OF_TIMING_KEYS - @relay_timing.keys
        unknown = @relay_timing.keys - LIST_OF_TIMING_KEYS
        raise Refusal, "relay_timing lacks #{missing.join(", ")}" unless missing.empty?
        raise Refusal, "relay_timing names #{unknown.join(", ")}, which the build does not read" unless unknown.empty?
        list_of_bad_keys = @relay_timing.reject { |_, value| value.is_a?(Integer) && value.positive? }.keys
        raise Refusal, "relay_timing #{list_of_bad_keys.join(", ")} must be whole positive milliseconds" unless list_of_bad_keys.empty?
        @relay_timing
      end
    end

    # The Crystal source build/mac/mac_app_settings.cr: <crystal_module>::Mac::APP_SETTINGS,
    # and RELAY_SETTINGS and RELAY_TIMING (nil for a game with no relay).
    class MacAppSettingsSource
      def initialize(config, bindings, relay_settings = nil)
        @config = config
        @bindings = bindings
        @relay_settings = relay_settings
      end

      def perform
        <<~CR
          # Written by the kit's tooling/build_mac_app.rb from config/mac_app.json#{@bindings.empty? ? "" : " and config/bindings.json"}; do not edit.
          module #{@config.crystal_module}::Mac
            APP_SETTINGS = AmberGameKit::Mac::AppSettings.new(
              bundle_identifier: #{@config.fetch("bundle_identifier").to_s.to_json},
              display_name: #{@config.fetch("display_name").to_s.to_json},
              window_scale: #{Float(@config.fetch("window_scale"))},
              frames_per_second: #{Integer(@config.fetch("frames_per_second"))},
              keyboard_binding_overrides: #{keyboard_bindings})
            RELAY_SETTINGS = #{@relay_settings ? @relay_settings.source : "nil.as(AmberGameKit::Mac::RelaySettings?)"}
            RELAY_TIMING   = #{@relay_settings ? @relay_settings.timing_source : "nil.as(AmberGameKit::Mac::RelayTiming?)"}
          end
        CR
      end

      private

      def keyboard_bindings
        return "AmberGameKit::Mac::KeyboardBindings.new" if @bindings.empty?
        list_of_entries = @bindings.list_by_direction_by_action.map do |action, by_direction|
          list_of_arguments = by_direction.map do |direction, list_of_names|
            codes = list_of_names.map { |name| "AmberGameKit::Mac::MacKeyCode.key_code_for(#{name.to_json})" }
            "#{direction}: [#{codes.join(", ")}] of UInt16"
          end
          "      #{action.to_json} => AmberGameKit::Mac::KeyBinding.new(#{list_of_arguments.join(", ")}),"
        end
        "AmberGameKit::Mac::KeyboardBindings.new({\n#{list_of_entries.join("\n")}\n    } of String => AmberGameKit::Mac::KeyBinding)"
      end
    end

    # The command: build, sign, notarize.
    # The Homebrew keg the `crystal-alpha` on PATH comes from, checked
    # against the lock: its folder must be the lock's pkg_version (kegs of one
    # Crystal release, such as 1.22.3-incremental-8 and -9, print the same
    # version line, so only the keg tells them apart), and the files the build
    # runs must hash to crystal_alpha.poured_keg_sha256 for the bottle this Mac
    # pours: the compiler binary (libexec/<formula>-bin), the bin/crystal-alpha
    # wrapper that runs it, and the standard library its CRYSTAL_PATH names
    # (share/<formula>/src, hashed as Tooling.tree_sha256 hashes a folder).
    # The pins are the files as Homebrew pours the locked bottle under the
    # lock's homebrew_prefix (tooling/record_poured_keg_sha256.rb measures
    # them), so a compiler built from source, a keg poured under another
    # prefix and a hand-edited standard library are all refused. perform
    # answers the receipt's compiler_keg: the keg path, its version, the
    # bottle tag and each sha256.
    class ResolveCompilerKeg
      def initialize(pin:, path_env: ENV["PATH"].to_s, bottle_tag: nil)
        @pin = pin
        @path_env = path_env
        @bottle_tag = bottle_tag
      end

      def perform
        command = list_of_path_folders.map { |folder| File.join(folder, "crystal-alpha") }.find { |path| File.file?(path) && File.executable?(path) }
        raise Refusal, "no crystal-alpha on PATH" unless command
        resolved = File.realpath(command)
        keg_path = resolved[%r{\A(.*/Cellar/#{Regexp.escape(formula_name)}/[^/]+)/}, 1]
        raise Refusal, "crystal-alpha at #{command} (#{resolved}) is not in a #{formula_name} Homebrew keg; the lock wants #{wanted_keg}" unless keg_path
        version = File.basename(keg_path)
        unless version == wanted_keg
          raise Refusal, "crystal-alpha at #{command} comes from the #{formula_name} keg #{version}; toolchain.lock.json wants #{wanted_keg} " \
                         "(put /opt/homebrew/Cellar/#{formula_name}/#{wanted_keg}/bin first on PATH)"
        end
        compiler_binary = File.join(keg_path, "libexec", "#{formula_name}-bin")
        compiler_binary = resolved unless File.file?(compiler_binary)
        stdlib = File.join(keg_path, "share", formula_name, "src")
        bottle_tag, keg_pin = poured_keg_pin
        sha256_by_part = {
          "compiler_binary" => Digest::SHA256.file(compiler_binary).hexdigest,
          "wrapper" => Digest::SHA256.file(resolved).hexdigest,
          "stdlib_tree" => File.directory?(stdlib) ? Tooling.tree_sha256(stdlib) : "missing",
        }
        refuse_unpinned_files(keg_path, bottle_tag, keg_pin, sha256_by_part)
        { "path" => keg_path, "version" => version, "bottle_tag" => bottle_tag,
          "binary" => compiler_binary, "binary_sha256" => sha256_by_part.fetch("compiler_binary"),
          "wrapper" => resolved, "wrapper_sha256" => sha256_by_part.fetch("wrapper"),
          "stdlib" => stdlib, "stdlib_tree_sha256" => sha256_by_part.fetch("stdlib_tree") }
      end

      private

      def formula_name
        @pin.fetch("formula").split("/").last
      end

      def wanted_keg
        @pin["pkg_version"] || @pin.fetch("version")
      end

      # The lock's poured_keg_sha256 entry for the bottle this Mac pours, as [tag, entry].
      def poured_keg_pin
        pin_by_tag = @pin["poured_keg_sha256"] || {}
        host_tag = @bottle_tag || ToolchainOnThisMachine.new.bottle_platform
        tag = Tooling.bottle_tag_for(pin_by_tag.keys, host_tag)
        raise Refusal, "toolchain.lock.json has no crystal_alpha.poured_keg_sha256 for #{host_tag}, so the compiler cannot be checked" unless tag
        [tag, pin_by_tag.fetch(tag)]
      end

      def refuse_unpinned_files(keg_path, bottle_tag, keg_pin, sha256_by_part)
        list_of_differences = sha256_by_part.reject { |part, sha256| keg_pin[part] == sha256 }.map do |part, sha256|
          "#{part} sha256 #{sha256}, lock says #{keg_pin[part].inspect}"
        end
        return if list_of_differences.empty?
        raise Refusal, "crystal-alpha's keg #{keg_path} is not the #{bottle_tag} bottle poured under #{keg_pin["homebrew_prefix"]} " \
                       "that toolchain.lock.json pins:\n  #{list_of_differences.join("\n  ")}\n" \
                       "reinstall crystal-alpha from the locked bottle (guide step 2)"
      end

      def list_of_path_folders
        @path_env.split(File::PATH_SEPARATOR).reject(&:empty?)
      end
    end

    # The shim this tool compiles comes from its own kit (kit_root); the game's
    # Crystal, LibGameShell and the relay structs included, compiles from the
    # kit in the game's lib/amber_game_kit. Two different kits link a shim
    # against bindings of another layout and corrupt memory silently, so the
    # build goes ahead only when they are one kit:
    #   - the same folder (the documented path, lib/amber_game_kit/tooling/,
    #     and the kit's own sample game, whose lib/ links back to the kit); or
    #   - the same commit (kit_root's git HEAD and the game's shard.lock pin)
    #     with every mac/native source and lib_game_shell.cr hashing the same.
    # A kit checkout with uncommitted changes is refused like a dirty game tree.
    # perform answers what the receipt records: kit_commit, the commit of the kit
    # actually built (its git HEAD, or the game's pin when the tool runs from the
    # game's lib/), and kit_commit_pinned, the game's shard.lock pin (nil for a path pin).
    class CheckGameCompilesToolKit
      BINDINGS_SOURCE = File.join("src", "amber_game_kit", "mac", "lib_game_shell.cr")

      def initialize(game_root:, kit_root:)
        @game_root = File.expand_path(game_root)
        @kit_root = File.expand_path(kit_root)
      end

      def perform
        game_kit = File.join(@game_root, "lib", "amber_game_kit")
        raise Refusal, "#{game_kit} is missing; install the game's shards first (shards-alpha install --frozen)" unless File.directory?(game_kit)
        refuse_dirty_kit_checkout
        pinned = Tooling.locked_kit_commit(File.join(@game_root, "shard.lock"))
        built = Tooling.built_kit_commit(@kit_root)
        refuse_other_kit(game_kit, pinned, built) unless File.realpath(game_kit) == File.realpath(@kit_root)
        { "kit_commit" => built || "unknown", "kit_commit_pinned" => pinned }
      end

      # sha256 of every file the shim and its Crystal bindings are made from, by path inside the kit.
      def self.sha256_by_shim_file(kit_root)
        list_of_paths = Dir.glob(File.join(kit_root, "mac", "native", "*")).select { |path| File.file?(path) }.sort
        list_of_paths << File.join(kit_root, BINDINGS_SOURCE) if File.file?(File.join(kit_root, BINDINGS_SOURCE))
        list_of_paths.map { |path| [path.sub("#{kit_root}/", ""), Digest::SHA256.file(path).hexdigest] }.to_h
      end

      private

      def kit_checkout?
        File.exist?(File.join(@kit_root, ".git"))
      end

      def refuse_dirty_kit_checkout
        return unless kit_checkout?
        changes = BuildMacApp.uncommitted_changes(@kit_root)
        raise Refusal, "the kit checkout #{@kit_root} has uncommitted changes; the receipt must name the kit that was built:\n#{changes}" unless changes.empty?
      end

      def refuse_other_kit(game_kit, pinned, built)
        unless pinned && built && pinned == built
          raise Refusal, "the game compiles the kit in #{game_kit} (pinned #{pinned || "by path"}), but this tool's shim comes from " \
                         "#{@kit_root} (#{built || "no commit"}); run lib/amber_game_kit/tooling/build_mac_app.rb, or pin the game to #{built || "this kit"}"
        end
        tool_files = CheckGameCompilesToolKit.sha256_by_shim_file(@kit_root)
        game_files = CheckGameCompilesToolKit.sha256_by_shim_file(game_kit)
        differing = (tool_files.keys | game_files.keys).reject { |path| tool_files[path] == game_files[path] }.sort
        return if differing.empty?
        raise Refusal, "the game's #{game_kit} and this tool's kit #{@kit_root} share commit #{built}, but these differ: #{differing.join(", ")}"
      end
    end

    class BuildMacApp
      BUILD_FOLDER = File.join("build", "mac")
      SHIM_RELAY_SOURCES = %w[game_shell_relay.m game_shell_relay_table.c].freeze
      ALLOWED_LIBRARY_PREFIXES = ["/usr/lib/", "/System/Library/Frameworks/"].freeze
      ASAN_LIBRARY = "@rpath/libclang_rt.asan_osx_dynamic.dylib".freeze
      SIGN_PROBE_SECONDS = 20
      LIST_OF_STEPS = %w[build sign notarize all].freeze
      # The single-thread scheduler: under execution contexts the monitor thread can move the main
      # fiber, AppKit's frames and all, to a pool thread during a Fiber.syscall (GK8M2 pool crash).
      # src/amber_game_kit/mac/run_game_shell.cr refuses to compile without it.
      MAC_RUNTIME_FLAGS = %w[-Dwithout_mt].freeze

      def initialize(list_of_arguments, kit_root: KIT_ROOT)
        arguments = list_of_arguments.dup
        @game_root = Tooling.take_game_root(arguments)
        @is_unsigned = Tooling.take_flag?(arguments, "--unsigned")
        @list_of_diagnostics = []
        @list_of_diagnostics << "release_unplugged_controllers_at_once" if Tooling.take_flag?(arguments, "--release-unplugged-controllers-at-once")
        @list_of_diagnostics << "address_sanitizer" if Tooling.take_flag?(arguments, "--address-sanitizer")
        @list_of_diagnostics << "pool_diagnostics" if Tooling.take_flag?(arguments, "--pool-diagnostics")
        @step = arguments.shift || (@is_unsigned || !@list_of_diagnostics.empty? ? "build" : "all")
        raise Refusal, "unknown step or option #{@step}: #{LIST_OF_STEPS.join(", ")}, --unsigned, --game-root DIR" unless LIST_OF_STEPS.include?(@step)
        raise Refusal, "unexpected #{arguments.join(" ")}" unless arguments.empty?
        raise Refusal, "--unsigned builds only; #{@step} signs" if @is_unsigned && @step != "build"
        raise Refusal, "a diagnostic build (#{@list_of_diagnostics.join(", ")}) is never signed or notarized; use the build step" if !@list_of_diagnostics.empty? && @step != "build"
        @kit_root = kit_root
      end

      def perform
        Dir.chdir(@game_root) do
          refuse_unless_apple_silicon
          @config = MacAppConfig.new(@game_root).perform
          FileUtils.mkdir_p(BUILD_FOLDER)
          @receipt_path = File.join(BUILD_FOLDER, "BUILD_RECEIPT.json")
          @receipt = @step == "build" || @step == "all" || !File.exist?(@receipt_path) ? {} : JSON.parse(File.read(@receipt_path))
          build if %w[build all].include?(@step)
          sign if %w[sign all].include?(@step)
          notarize if %w[notarize all].include?(@step)
          File.write(@receipt_path, JSON.pretty_generate(@receipt) + "\n")
          puts "Receipt: #{File.join(@game_root, @receipt_path)}"
        end
      end

      # The kit's native shim: mac/native/ beside this tool's tooling/ folder
      # (lib/amber_game_kit/mac/native/ in a game, the checkout's own in the kit).
      def shim_source
        path = File.join(@kit_root, "mac", "native", "game_shell.m")
        raise Refusal, "the kit's native shim is missing at #{path}" unless File.exist?(path)
        path
      end

      # Every source of the shim: the window and frame loop, the relay sockets and their slot table.
      def list_of_shim_sources
        [shim_source] + SHIM_RELAY_SOURCES.map do |name|
          path = File.join(@kit_root, "mac", "native", name)
          raise Refusal, "the kit's native shim is missing #{path}" unless File.exist?(path)
          path
        end
      end

      # The receipt names the commit it was built from, so the tree must be that
      # commit: any change, untracked files included, refuses the build.
      def self.uncommitted_changes(directory)
        output, status = Open3.capture2e("git", "-C", directory, "status", "--porcelain")
        raise Refusal, "#{directory} is not a git checkout; the receipt must name a commit" unless status.success?
        output.strip
      end

      private

      def run(*command, env: {})
        output, status = Open3.capture2e(env, *command)
        raise Refusal, "#{command.join(" ")} failed:\n#{output}" unless status.success?
        output
      end

      def refuse_unless_apple_silicon
        raise Refusal, "Mac apps are built on Apple Silicon macOS only" unless RUBY_PLATFORM.include?("darwin") && `uname -m`.strip == "arm64"
      end

      def diagnostic?
        !@list_of_diagnostics.empty?
      end

      def app_path
        File.join(BUILD_FOLDER, "#{@config.fetch("display_name")}.app")
      end

      def executable_path
        File.join(app_path, "Contents", "MacOS", @config.executable_name)
      end

      def binary_path
        File.join(BUILD_FOLDER, @config.executable_name)
      end

      def zip_path
        File.join(BUILD_FOLDER, "#{@config.fetch("display_name").delete(" ")}-#{@config.fetch("version")}.zip")
      end

      # --- build ---

      def build
        changes = BuildMacApp.uncommitted_changes(@game_root)
        raise Refusal, "commit or set aside these changes first; the receipt must name the code that was built:\n#{changes}" unless changes.empty?
        kit_commits = CheckGameCompilesToolKit.new(game_root: @game_root, kit_root: @kit_root).perform
        compiler = check_compiler
        compiler_keg = ResolveCompilerKeg.new(pin: Tooling.toolchain_lock(@kit_root).fetch("crystal_alpha")).perform
        bindings = SharedBindings.from_game(@game_root)
        list_of_shim_objects = list_of_shim_sources.map do |source|
          object = File.join(BUILD_FOLDER, "#{File.basename(source, ".*")}.o")
          run("clang", *(source.end_with?(".m") ? ["-fobjc-arc"] : ["-std=c11"]), *shim_optimization_flags, "-Wall", "-Wextra", "-Werror",
              "-Wno-unused-parameter", "-arch", "arm64", "-mmacosx-version-min=#{@config.minimum_macos}", *shim_diagnostic_flags,
              "-c", source, "-o", object)
          File.expand_path(object)
        end
        relay_settings = MacRelaySettings.from_game(@game_root, @config)
        File.write(File.join(BUILD_FOLDER, "mac_app_settings.cr"), MacAppSettingsSource.new(@config, bindings, relay_settings).perform)
        link_flags = (list_of_shim_objects + (@list_of_diagnostics.include?("address_sanitizer") ? ["-fsanitize=address"] : [])).join(" ")
        link_output = run("crystal-alpha", "build", @config.entry_point, "--release", "-Dmacos", *MAC_RUNTIME_FLAGS, "-o", binary_path,
                          "--link-flags", link_flags, env: { "MACOSX_DEPLOYMENT_TARGET" => @config.minimum_macos })
        raise Refusal, "the build printed warnings:\n#{link_output}" unless link_output.strip.empty?
        check_minimum_macos(binary_path)
        list_of_libraries = check_linked_libraries(binary_path)
        assemble_bundle
        @receipt.merge!(
          "built_at" => Time.now.utc.iso8601, "compiler" => compiler, "compiler_keg" => compiler_keg, "game_root" => @game_root,
          "game_commit" => Tooling.git_head(@game_root), "tree_clean" => true,
          "kit_commit" => kit_commits.fetch("kit_commit"), "kit_commit_pinned" => kit_commits.fetch("kit_commit_pinned"),
          "shim_sha256" => Digest::SHA256.file(shim_source).hexdigest,
          "shim_sha256_by_file" => list_of_shim_sources.map { |source| [File.basename(source), Digest::SHA256.file(source).hexdigest] }.to_h,
          "relay_routes" => relay_settings ? relay_settings.list_of_routes : [], "minos" => @config.minimum_macos,
          "linked_libraries" => list_of_libraries, "binary_sha256" => Digest::SHA256.file(binary_path).hexdigest,
          "keyboard_bindings" => bindings.empty? ? "page layer defaults" : "config/bindings.json",
          "signed" => false, "diagnostic_options" => @list_of_diagnostics, "runtime_flags" => MAC_RUNTIME_FLAGS)
        @receipt["unsigned_by_request"] = true if @is_unsigned
        puts "Built #{File.join(@game_root, app_path)}#{diagnostic? ? " (diagnostic: #{@list_of_diagnostics.join(", ")})" : ""}"
      end

      def shim_optimization_flags
        @list_of_diagnostics.include?("address_sanitizer") ? ["-O1", "-g", "-fno-omit-frame-pointer"] : ["-O2"]
      end

      def shim_diagnostic_flags
        flags = []
        flags << "-DGAME_SHELL_RELEASE_UNPLUGGED_CONTROLLERS_AT_ONCE" if @list_of_diagnostics.include?("release_unplugged_controllers_at_once")
        flags << "-fsanitize=address" if @list_of_diagnostics.include?("address_sanitizer")
        flags << "-DGAME_SHELL_POOL_DIAGNOSTICS" if @list_of_diagnostics.include?("pool_diagnostics")
        flags
      end

      def check_compiler
        wanted = Tooling.toolchain_lock(@kit_root).fetch("crystal_alpha").fetch("version_line")
        found = `crystal-alpha --version`.lines.first.to_s.strip
        raise Refusal, "crystal-alpha says #{found.inspect}; the kit's toolchain.lock.json wants #{wanted.inspect}" unless found == wanted
        found
      end

      def check_minimum_macos(path)
        found = run("vtool", "-show-build", path)[/minos (\S+)/, 1]
        raise Refusal, "#{path} records minos #{found}; config/mac_app.json says #{@config.minimum_macos}" unless found == @config.minimum_macos
      end

      def check_linked_libraries(path)
        list_of_libraries = run("otool", "-L", path).lines.drop(1).map { |line| line.strip.split(" (").first }
        outside = list_of_libraries.reject do |library|
          ALLOWED_LIBRARY_PREFIXES.any? { |prefix| library.start_with?(prefix) } ||
            (@list_of_diagnostics.include?("address_sanitizer") && library == ASAN_LIBRARY)
        end
        raise Refusal, "#{path} links libraries outside the system: #{outside.join(", ")}" unless outside.empty?
        list_of_libraries
      end

      def assemble_bundle
        FileUtils.rm_rf(app_path)
        FileUtils.mkdir_p(File.dirname(executable_path))
        FileUtils.mkdir_p(File.join(app_path, "Contents", "Resources"))
        FileUtils.cp(binary_path, executable_path)
        File.write(File.join(app_path, "Contents", "Info.plist"), info_plist)
        icon = @config.optional("icon_file")
        if icon
          raise Refusal, "icon_file #{icon} is missing" unless File.exist?(icon)
          FileUtils.cp(icon, File.join(app_path, "Contents", "Resources", "AppIcon.icns"))
        end
        bundle_address_sanitizer_runtime if @list_of_diagnostics.include?("address_sanitizer")
      end

      # The ASan runtime goes into Contents/Frameworks, found through an rpath, so the app runs on a mini without Xcode's path.
      def bundle_address_sanitizer_runtime
        runtime = run("clang", "-print-file-name=libclang_rt.asan_osx_dynamic.dylib").strip
        raise Refusal, "clang has no AddressSanitizer runtime at #{runtime}" unless File.exist?(runtime)
        frameworks = File.join(app_path, "Contents", "Frameworks")
        FileUtils.mkdir_p(frameworks)
        FileUtils.cp(runtime, frameworks)
        run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", executable_path)
        run("codesign", "--force", "--sign", "-", File.join(frameworks, File.basename(runtime)))
        run("codesign", "--force", "--sign", "-", executable_path)
      end

      def info_plist
        entries = {
          "CFBundleDevelopmentRegion" => "en", "CFBundleExecutable" => @config.executable_name,
          "CFBundleIdentifier" => @config.fetch("bundle_identifier"), "CFBundleInfoDictionaryVersion" => "6.0",
          "CFBundleName" => @config.fetch("display_name"), "CFBundleDisplayName" => @config.fetch("display_name"),
          "CFBundlePackageType" => "APPL", "CFBundleShortVersionString" => @config.fetch("version"),
          "CFBundleVersion" => @config.fetch("build_number"), "LSMinimumSystemVersion" => @config.minimum_macos,
          "LSApplicationCategoryType" => @config.fetch("category"), "NSHighResolutionCapable" => true,
          "GCSupportsControllerUserInteraction" => true, "LSSupportsGameMode" => true,
        }
        entries["CFBundleIconFile"] = "AppIcon" if @config.optional("icon_file")
        entries["NSHumanReadableCopyright"] = @config.optional("copyright") if @config.optional("copyright")
        body = entries.map do |key, value|
          rendered = value == true ? "<true/>" : "<string>#{value.to_s.gsub("&", "&amp;").gsub("<", "&lt;")}</string>"
          "  <key>#{key}</key>\n  #{rendered}"
        end.join("\n")
        <<~PLIST
          <?xml version="1.0" encoding="UTF-8"?>
          <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
          <plist version="1.0">
          <dict>
          #{body}
          </dict>
          </plist>
        PLIST
      end

      # --- sign ---

      def sign
        raise Refusal, "#{app_path} is missing: run the build step first" unless File.exist?(executable_path)
        raise Refusal, "#{app_path} is a diagnostic build (#{@receipt["diagnostic_options"].join(", ")}); it is never signed" unless Array(@receipt["diagnostic_options"]).empty?
        identity = @config.optional("signing_identity")
        raise Refusal, "config/mac_app.json has no signing_identity; build with --unsigned, or add one" unless identity
        probe_signing_key(identity)
        run("codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, app_path)
        run("codesign", "--verify", "--strict", "--deep", "--verbose=2", app_path)
        details = run("codesign", "-dvvv", app_path)
        @receipt.merge!("signed" => true, "signed_at" => Time.now.utc.iso8601, "signing_identity" => identity,
                        "codesign_details" => details.lines.map(&:strip).grep(/^(Authority|TeamIdentifier|Identifier|Runtime Version|Timestamp|CDHash)=/))
        puts "Signed #{app_path}"
      end

      # Signs a throwaway file first with a time limit, so a keychain prompt fails the step instead of waiting on someone's screen.
      def probe_signing_key(identity)
        probe = File.join(BUILD_FOLDER, "sign_probe")
        FileUtils.cp("/usr/bin/true", probe)
        pid = Process.spawn("codesign", "--force", "--sign", identity, probe, out: File::NULL, err: File::NULL)
        Timeout.timeout(SIGN_PROBE_SECONDS) { Process.wait(pid) }
        raise Refusal, "the signing key #{identity.inspect} could not sign a probe file" unless $?.success?
      rescue Timeout::Error
        Process.kill("TERM", pid)
        raise Refusal, "signing waited more than #{SIGN_PROBE_SECONDS} s (a keychain prompt?); nothing was signed"
      ensure
        FileUtils.rm_f(probe) if probe
      end

      # --- notarize ---

      def notarize
        raise Refusal, "#{app_path} is not signed: run the sign step first" unless @receipt["signed"] == true
        profile = @config.optional("notary_profile")
        raise Refusal, "config/mac_app.json has no notary_profile" unless profile
        run("codesign", "--verify", "--strict", "--deep", app_path)
        FileUtils.rm_f(zip_path)
        run("ditto", "-c", "-k", "--keepParent", app_path, zip_path)
        answer = run("xcrun", "notarytool", "submit", zip_path, "--keychain-profile", profile, "--wait", "--output-format", "json")
        result = JSON.parse(answer[/\{.*\}/m])
        @receipt["notary_submission"] = result.select { |key, _| %w[id status].include?(key) }
        raise Refusal, "notarization answered #{result["status"]}: xcrun notarytool log #{result["id"]} --keychain-profile #{profile}" unless result["status"] == "Accepted"
        run("xcrun", "stapler", "staple", app_path)
        assessment = run("spctl", "--assess", "--type", "execute", "-vv", app_path)
        FileUtils.rm_f(zip_path)
        run("ditto", "-c", "-k", "--keepParent", app_path, zip_path)
        @receipt.merge!("notarized_at" => Time.now.utc.iso8601, "gatekeeper" => assessment.lines.map(&:strip),
                        "stapled_zip" => zip_path, "stapled_zip_sha256" => Digest::SHA256.file(zip_path).hexdigest)
        puts "Notarized and stapled #{app_path}; #{zip_path}"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    AmberGameKit::Tooling::BuildMacApp.new(ARGV).perform
  end
end

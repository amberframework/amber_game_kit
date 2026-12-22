#!/usr/bin/ruby
# Checks every pinned tool against toolchain.lock.json and stops on the first
# run with any mismatch. Every build, playtest, soak, deploy and CI job runs it first.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/verify_toolchain.rb [--toolchain-dir DIR] [--game-root DIR] [--linux-relay]
#
# Checks:
# - crystal-alpha comes from the pinned agent-crystal formula at the pinned
#   version, the tap is checked out at the locked tap_commit, the tap's
#   bottle sha256 for this platform matches the lock, and
#   `crystal-alpha --version` prints the pinned line.
# - minecart (shards-alpha) comes from amberframework/homebrew-amber_cli at
#   the pinned version and bottle sha256; a shards-alpha from the conflicting
#   crimson-knight/homebrew-tap formula is refused.
# - each keg is the locked pkg_version (version and revision), poured from a
#   bottle. On a Mac newer than the newest bottle a formula publishes,
#   Homebrew pours the newest older-tag bottle; that tag's sha256 is checked.
# - the Homebrew dependencies the two formulas run with (llvm@21, pkgconf and
#   their own) are installed at the locked pkg_version from a bottle, and
#   crystal-alpha's install receipt names those same versions.
#   install_homebrew_dependencies.rb installs them from the locked bottles.
# - wasm-opt: the first wasm-opt on the PATH build_wasm.rb uses (the
#   toolchain's binaryen/bin first) is the toolchain's own when it has one,
#   and prints the pinned version.
# - wasm-ld: the first wasm-ld on the build PATH is the WASI SDK's own.
# - with --linux-relay only (build_linux_relay.rb and deploy.rb pass it): the
#   Linux relay's linker, ld.lld from the locked lld@21 keg, is installed
#   from its bottle and prints the locked version line. A wasm-only build
#   never needs it.
# - the WASI SDK, wasm32 library, binaryen and Chrome for Testing trees exist
#   in the toolchain directory, the fetch receipt names each locked archive
#   sha256, and each tree still hashes to the tree sha256 the receipt
#   recorded when it was unpacked.
# - a refused crystal-alpha or minecart comes with the pinned version and the
#   command that puts this Mac on it (return_to_pin).
# - Chrome for Testing prints the locked version line.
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
      # Answers [output, success?], stdout and stderr together.
      def run(list_of_words, env = {})
        output, status = Open3.capture2e(env, *list_of_words)
        [output, status.success?]
      rescue SystemCallError => error
        [error.message, false]
      end

      # Answers [stdout, success?] for a command whose stdout is parsed (brew's
      # JSON, a repository path). A warning Homebrew prints on stderr, such as
      # a refused API cache write when the user does not own the prefix, stays
      # out of what is parsed.
      def run_for_stdout(list_of_words, env = {})
        output, _warnings, status = Open3.capture3(env, *list_of_words)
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
        output, is_ok = run_for_stdout(["brew", "info", "--json=v2", name])
        return nil unless is_ok
        (JSON.parse(output)["formulae"] || []).first
      rescue JSON::ParserError
        nil
      end

      # The commit a tapped Homebrew repository is checked out at, or nil.
      def tap_head(tap_name)
        repository, is_ok = run_for_stdout(["brew", "--repo", tap_name])
        return nil unless is_ok
        head, is_head_ok = run_for_stdout(["git", "-C", repository.strip, "rev-parse", "HEAD"])
        is_head_ok ? head.strip : nil
      end

      def install_receipt(cellar_version_dir)
        path = File.join(cellar_version_dir, "INSTALL_RECEIPT.json")
        File.exist?(path) ? JSON.parse(File.read(path)) : nil
      end

      def directory?(path)
        File.directory?(path)
      end

      def tree_sha256(path)
        Tooling.tree_sha256(path)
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

      # Homebrew's bottle tag for this machine, such as arm64_tahoe.
      def bottle_platform
        os_version = run_for_stdout(["sw_vers", "-productVersion"]).first.to_i
        arch = RbConfig::CONFIG["host_cpu"].start_with?("arm", "aarch64") ? "arm64" : "x86_64"
        return "#{arch}_linux" unless RbConfig::CONFIG["host_os"].include?("darwin")
        "#{arch}_#{MACOS_NAME_BY_MAJOR_VERSION.fetch(os_version, os_version.to_s)}"
      end

      # The keg Homebrew's opt link for formula_name points at, or nil.
      def opt_keg(formula_name)
        prefix, is_ok = run_for_stdout(["brew", "--prefix"])
        return nil unless is_ok
        opt = File.join(prefix.strip, "opt", formula_name)
        File.exist?(opt) ? File.realpath(opt) : nil
      end

      def env_path
        ENV["PATH"]
      end
    end

    # macOS bottle tag names, oldest first; Homebrew pours the newest one no
    # newer than the machine when a formula has no bottle for the machine's own.
    MACOS_NAME_BY_MAJOR_VERSION = { 14 => "sonoma", 15 => "sequoia", 26 => "tahoe", 27 => "golden_gate" }.freeze

    # The bottle tag Homebrew pours on a host_tag machine, from the tags a
    # formula publishes: the host's own, else (macOS only) the newest older
    # macOS tag of the same architecture. Nil when none fits.
    def self.bottle_tag_for(list_of_tags, host_tag)
      return host_tag if list_of_tags.include?(host_tag)
      arch, _separator, name = host_tag.partition("_")
      list_of_names = MACOS_NAME_BY_MAJOR_VERSION.values
      host_index = list_of_names.index(name)
      return nil unless host_index
      list_of_names[0...host_index].reverse_each do |older_name|
        tag = "#{arch}_#{older_name}"
        return tag if list_of_tags.include?(tag)
      end
      nil
    end

    # Holds the machine to the lock; perform raises Refusal listing every problem.
    class VerifyPinnedToolchain
      attr_reader :list_of_problems, :list_of_notes, :list_of_passes

      def initialize(lock:, machine:, toolchain_dir:, game_root:, is_override_dir: false, is_linux_relay_checked: false)
        @lock = lock
        @machine = machine
        @toolchain_dir = toolchain_dir
        @game_root = game_root
        @is_override_dir = is_override_dir
        @is_linux_relay_checked = is_linux_relay_checked
      end

      def perform
        @list_of_problems = []
        @list_of_notes = []
        @list_of_passes = []
        check_crystal_alpha
        check_minecart
        check_homebrew_dependencies
        check_wasm_opt
        check_wasm_ld
        check_linux_linker if @is_linux_relay_checked
        check_toolchain_trees
        check_chrome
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
        count_before_keg = @list_of_problems.size
        if path
          check_installed_keg(command_name, pin, path, formula_name)
        else
          problem("#{command_name} is not on PATH")
        end
        is_keg_wrong = @list_of_problems.size > count_before_keg
        expected_tap = pin["formula"].split("/")[0, 2].join("/")
        head = @machine.tap_head(expected_tap)
        is_tap_moved = head != pin.fetch("tap_commit")
        problem("the #{expected_tap} tap is at #{head.inspect}, lock says #{pin["tap_commit"]}") if is_tap_moved
        count_before_formula = @list_of_problems.size
        formula = @machine.brew_formula(pin["formula"])
        check_tap_formula(command_name, pin, formula)
        is_formula_wrong = !formula.nil? && @list_of_problems.size > count_before_formula
        # A tap already at the locked commit whose formula differs from the
        # lock would install a bottle the lock does not name: no command then.
        # A formula Homebrew does not load yet (untrusted) is no such case.
        is_repairable = is_tap_moved || !is_formula_wrong
        problem(return_to_pin(command_name, pin, is_keg_replaced: is_keg_wrong)) if (is_keg_wrong || is_tap_moved) && is_repairable
        pass("#{command_name} #{pin["version"]} (#{path})") if @list_of_problems.none? { |text| text.include?(command_name) || text.include?(pin["formula"]) }
      end

      # The command on PATH runs from the pinned keg, poured from the pinned
      # tap's bottle, and prints the pinned version line.
      def check_installed_keg(command_name, pin, path, formula_name)
        cellar_dir = path[%r{\A(.*/Cellar/#{Regexp.escape(formula_name)}/[^/]+)/}, 1]
        locked_keg = pin["pkg_version"] || pin.fetch("version")
        installed_keg = cellar_dir && File.basename(cellar_dir)
        installed_keg = installed_keg.sub(/_\d+\z/, "") if installed_keg && pin["pkg_version"].nil?
        if installed_keg != locked_keg
          problem("#{command_name} resolves to #{path}, not the #{pin["formula"]} #{locked_keg} keg")
        end
        receipt = cellar_dir && @machine.install_receipt(cellar_dir)
        problem("#{command_name} at #{cellar_dir} was built from source, not poured from the locked bottle") if receipt && receipt["poured_from_bottle"] == false
        expected_tap = pin["formula"].split("/")[0, 2].join("/")
        if receipt && receipt.dig("source", "tap") != expected_tap
          problem("#{command_name} was installed from #{receipt.dig("source", "tap").inspect}, not #{expected_tap}")
        end
        output, is_ok = @machine.run([path, "--version"])
        first_line = output.to_s.lines.first.to_s.strip
        problem("#{command_name} --version printed #{first_line.inspect}, lock says #{pin["version_line"].inspect}") unless is_ok && first_line == pin["version_line"]
      end

      # The tap's formula names the locked version and this platform's locked bottle.
      def check_tap_formula(command_name, pin, formula)
        host_tag = @machine.bottle_platform
        list_of_formula_tags = formula ? (formula.dig("bottle", "stable", "files") || {}).keys : []
        platform = Tooling.bottle_tag_for(list_of_formula_tags, host_tag) || host_tag
        @list_of_notes << "#{pin["formula"]}: this #{host_tag} Mac runs the #{platform} bottle (the newest the formula publishes)" if platform != host_tag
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
      end

      # The line that tells a person what to do: the pinned version, and one
      # command that puts this Mac on it. The command checks the tap out at the
      # locked commit and stops if the tap has local edits. When the keg itself
      # is wrong it also trusts the two pinned formulas (Homebrew loads no other
      # tap's formula untrusted, and minecart depends on crystal-alpha's),
      # downloads the pinned bottle and then replaces every installed version,
      # so it works from an older and from a newer version alike.
      def return_to_pin(command_name, pin, is_keg_replaced:)
        formula = pin.fetch("formula")
        tap = formula.split("/")[0, 2].join("/")
        repository = %("$(brew --repo #{tap})")
        list_of_steps = ["export HOMEBREW_NO_AUTO_UPDATE=1", "brew tap #{tap}",
                         "git -C #{repository} fetch --quiet origin #{pin.fetch("tap_commit")}",
                         "git -C #{repository} checkout --quiet --detach #{pin.fetch("tap_commit")}",
                         "git -C #{repository} diff --quiet HEAD"]
        if is_keg_replaced
          list_of_trusted = %w[crystal_alpha minecart].map { |name| @lock.fetch(name).fetch("formula") }
          list_of_steps += ["brew trust --formula #{list_of_trusted.join(" ")}", "brew fetch #{formula}", "brew uninstall --ignore-dependencies --force #{formula.split("/").last}", "brew install #{formula}"]
        end
        "this kit pins #{command_name} #{pin["pkg_version"] || pin.fetch("version")}. To put this Mac on it, run: #{list_of_steps.join(" && ")}\n" \
          "    If this Mac was upgraded on purpose, move to a kit commit whose toolchain.lock.json pins the new version instead."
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

      # Each runtime dependency of crystal-alpha and minecart: the opt keg is
      # the locked pkg_version, poured from a bottle; the lock has a bottle
      # sha256 for the tag this Mac pours (install_homebrew_dependencies.rb
      # checks the bytes against it); and crystal-alpha was installed against
      # the same version.
      def check_homebrew_dependencies
        list_of_dependencies = @lock.fetch("list_of_homebrew_dependencies")
        linker_formula = @lock.fetch("linux_sysroot").fetch("linker").fetch("formula")
        list_of_dependencies = list_of_dependencies.reject { |pin| pin["formula"] == linker_formula } unless @is_linux_relay_checked
        host_tag = @machine.bottle_platform
        crystal_receipt = crystal_alpha_receipt
        list_of_dependencies.each do |pin|
          name = pin.fetch("formula")
          before = @list_of_problems.size
          keg = @machine.opt_keg(name)
          if keg.nil?
            problem("Homebrew dependency #{name} is not installed (run install_homebrew_dependencies.rb)")
            next
          end
          problem("#{name} is #{keg}, lock says #{pin["pkg_version"]}") unless File.basename(keg) == pin.fetch("pkg_version")
          receipt = @machine.install_receipt(keg)
          problem("#{name} at #{keg} was not poured from a bottle") unless receipt && receipt["poured_from_bottle"] == true
          problem("toolchain.lock.json has no #{name} bottle sha256 for #{host_tag}") unless Tooling.bottle_tag_for(pin.fetch("bottle_sha256").keys, host_tag)
          if crystal_receipt
            linked = (crystal_receipt["runtime_dependencies"] || []).find { |dependency| dependency["full_name"] == name }
            if linked && linked["pkg_version"] != pin["pkg_version"]
              problem("crystal-alpha was installed against #{name} #{linked["pkg_version"]}, lock says #{pin["pkg_version"]}")
            end
          end
          pass("#{name} #{pin["pkg_version"]} (#{keg})") if @list_of_problems.size == before
        end
      end

      def crystal_alpha_receipt
        path = @machine.resolve("crystal-alpha", @machine.env_path)
        cellar_dir = path && path[%r{\A(.*/Cellar/[^/]+/[^/]+)/}, 1]
        cellar_dir && @machine.install_receipt(cellar_dir)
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

      # Every locked archive (Chrome for Testing included, and
      # chrome-headless-shell once the receipt records a fetch of it) is
      # unpacked, was fetched at the locked sha256, and its tree still hashes
      # to what the fetch recorded, so an edited or swapped tree is refused.
      # The linker link_linux_relay.rb uses for the Linux relay prints the
      # locked version line.
      def check_linux_linker
        pin = @lock.fetch("linux_sysroot").fetch("linker")
        keg = @machine.opt_keg(pin.fetch("formula"))
        return problem("the Linux relay linker #{pin["formula"]} is not installed") unless keg
        linker = File.join(keg, pin.fetch("executable"))
        output, is_ok = @machine.run([linker, "--version"])
        first_line = output.to_s.lines.first.to_s.strip
        is_ok && first_line == pin.fetch("version_line") ? pass("Linux relay linker: #{first_line} (#{linker})") : problem("#{linker} --version printed #{first_line.inspect}, lock says #{pin["version_line"].inspect}")
      end

      def check_toolchain_trees
        receipt_text = @machine.read_file(File.join(@toolchain_dir, "toolchain_receipt.json"))
        receipt = receipt_text ? (JSON.parse(receipt_text) rescue {}) : nil
        list_of_entries = @lock.fetch("list_of_archives") + [@lock.fetch("chrome_for_testing").merge("name" => "chrome_for_testing")]
        # Only web_socket_transport_check.rb fetches chrome-headless-shell, so
        # it is held to the lock where a fetch of it was recorded.
        if receipt && receipt.dig("sha256_by_name", "chrome_headless_shell")
          list_of_entries += [@lock.fetch("chrome_headless_shell").merge("name" => "chrome_headless_shell")]
        end
        fetch_hint_by_name = { "chrome_for_testing" => "fetch_wasm_toolchain.rb --chrome",
                               "chrome_headless_shell" => "fetch_wasm_toolchain.rb --chrome-headless-shell" }
        list_of_entries.each do |archive|
          tree = File.join(@toolchain_dir, archive.fetch("install_as"))
          fetch_hint = fetch_hint_by_name.fetch(archive["name"], "fetch_wasm_toolchain.rb")
          next problem("#{archive["name"]} is missing: #{tree} (run #{fetch_hint})") unless @machine.directory?(tree)
          if receipt
            fetched_sha = receipt.dig("sha256_by_name", archive["name"])
            next problem("#{tree} was fetched with sha256 #{fetched_sha.inspect}, lock says #{archive["sha256"]}") unless fetched_sha == archive["sha256"]
            recorded_tree_sha = receipt.dig("tree_sha256_by_name", archive["name"])
            next problem("the receipt has no tree sha256 for #{tree} (run #{fetch_hint} again)") unless recorded_tree_sha
            actual_tree_sha = @machine.tree_sha256(tree)
            next problem("#{tree} hashes to #{actual_tree_sha}, the receipt recorded #{recorded_tree_sha} at unpacking") unless actual_tree_sha == recorded_tree_sha
            pass("#{archive["name"]} #{archive["version"]} sha256 #{fetched_sha[0, 12]}..., tree #{actual_tree_sha[0, 12]}...")
          elsif @is_override_dir
            @list_of_notes << "#{archive["name"]}: #{tree} is a local tree given with --toolchain-dir; it has no fetch receipt"
          else
            problem("#{@toolchain_dir} has no toolchain_receipt.json (run fetch_wasm_toolchain.rb)")
          end
        end
      end

      # Chrome for Testing in the toolchain prints the locked version.
      def check_chrome
        pin = @lock.fetch("chrome_for_testing")
        executable = File.join(@toolchain_dir, pin.fetch("executable"))

        return unless @machine.directory?(File.join(@toolchain_dir, pin.fetch("install_as")))
        output, is_ok = @machine.run([executable, "--version"])
        first_line = output.to_s.lines.first.to_s.strip
        expected = "Google Chrome for Testing #{pin.fetch("version")}"
        is_ok && first_line == expected ? pass(first_line) : problem("#{executable} --version printed #{first_line.inspect}, lock says #{expected.inspect}")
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
        return pass("Amber #{commit}") if list.include?(commit)
        problem(amber_refusal(commit, Tooling.locked_amber_version(relay_lock), list.last))
      end

      # Only a game on an older Amber is told to move its pin; a game on a
      # newer Amber, or one whose version this cannot order, is told what this
      # kit release supports and that a newer Amber needs a newer kit release.
      def amber_refusal(commit, version, newest_supported_commit)
        supported_version = @lock.fetch("supported_amber_version")
        supported = "This kit release supports Amber #{supported_version} (commit #{newest_supported_commit}) only"
        move_pin = "set amber's commit in relay/shard.yml to #{newest_supported_commit}, run `minecart install` in relay/, and commit both files"
        keep_pin = "a newer Amber needs a newer kit release: keep your Amber pin and move the kit once a release supports it"
        pinned = "relay/shard.lock pins Amber #{commit.inspect}#{" (#{version})" if version}"
        case Tooling.compare_amber_versions(version, supported_version)
        when -1 then "#{pinned}, older than this kit supports. #{supported}: #{move_pin}"
        when 1 then "#{pinned}, newer than this kit supports. #{supported}; #{keep_pin}"
        else "#{pinned}, which this kit does not support. #{supported}. If your commit is older, #{move_pin}; if it is newer, #{keep_pin}"
        end
      end
    end

    # Command line: answers the toolchain directory to build with.
    def self.verify_toolchain_from(list_of_arguments, machine: ToolchainOnThisMachine.new, kit_root: KIT_ROOT, output: $stdout)
      arguments = list_of_arguments.dup
      game_root = take_game_root(arguments)
      lock = toolchain_lock(kit_root)
      override = take_option(arguments, "--toolchain-dir")
      is_linux_relay_checked = take_flag?(arguments, "--linux-relay")
      toolchain_dir = override ? File.expand_path(override) : default_toolchain_dir(lock)
      verify = VerifyPinnedToolchain.new(lock: lock, machine: machine, toolchain_dir: toolchain_dir, game_root: game_root, is_override_dir: !override.nil?,
                                           is_linux_relay_checked: is_linux_relay_checked)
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

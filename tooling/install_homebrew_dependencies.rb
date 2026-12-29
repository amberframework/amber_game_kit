#!/usr/bin/ruby
# Installs the Homebrew dependencies crystal-alpha and minecart run with
# (toolchain.lock.json list_of_homebrew_dependencies) from the exact bottles
# the lock names, before the two formulas themselves. CI runs it; a Mac can too.
#
#   /usr/bin/ruby tooling/install_homebrew_dependencies.rb [--only FORMULA]
#
# --only installs just that one locked dependency (its own locked
# dependencies must already be in place).
#
# Read the formulas at the locked Homebrew core commit as data. Verify every
# selected bottle and version before replacing any keg. Passing the local
# bottle path to Homebrew keeps a later catalog update out of the selection.
#
# On a developer's Mac that step runs `brew uninstall --ignore-dependencies
# --force` on every installed version of these formulas (zstd, xz and lz4
# have many dependents), so every formula that uses them runs against the
# locked versions afterward. The README quick start says so too.
# verify_toolchain.rb then checks every installed keg against the lock.
require_relative "kit_tooling"
require_relative "verify_toolchain"
require "digest"
require "fileutils"
require "tmpdir"

module AmberGameKit
  module Tooling
    # Homebrew and ghcr.io on the real machine. Specs pass a fake.
    class HomebrewOnThisMachine
      # ghcr.io serves Homebrew's public bottles to this anonymous token.
      GHCR_ANONYMOUS_TOKEN = "QQ==".freeze
      # Installs touch only the locked formula: Homebrew neither updates
      # itself, nor upgrades or reinstalls other installed formulae that
      # depend on it (a runner image carries many).
      BREW_ENV = { "HOMEBREW_NO_AUTO_UPDATE" => "1", "HOMEBREW_NO_INSTALL_CLEANUP" => "1", "HOMEBREW_NO_ENV_HINTS" => "1",
                   "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" => "1", "HOMEBREW_NO_INSTALL_UPGRADE" => "1" }.freeze

      def bottle_platform
        ToolchainOnThisMachine.new.bottle_platform
      end

      def formula_source(commit, name)
        url = "https://raw.githubusercontent.com/Homebrew/homebrew-core/#{commit}/Formula/#{name[0]}/#{name}.rb"
        source, status = Open3.capture2("curl", "-fsSL", "--proto", "=https", "--retry", "5", "-A", PUBLIC_USER_AGENT, url)
        raise Refusal, "download failed: #{url}" unless status.success?
        source
      end

      def contains_formula?(path, name, version)
        entry = "#{name}/#{version}/.brew/#{name}.rb"
        listing, status = Open3.capture2e("/usr/bin/tar", "-tf", path, entry)
        status.success? && listing.lines.map(&:chomp) == [entry]
      end

      # The installed versions (keg names) of name; empty when none.
      def list_of_installed_versions(name)
        output, status = Open3.capture2e(BREW_ENV, "brew", "list", "--versions", name)
        status.success? ? output.split.drop(1) : []
      end

      # Homebrew reads a bottle's dependencies from its current catalog and
      # upgrades an installed one that is behind it. The lock names every
      # dependency and its order, so each file is poured on its own.
      def install(path)
        brew!("install", "--ignore-dependencies", path)
      end

      def uninstall(name)
        brew!("uninstall", "--ignore-dependencies", "--force", name)
      end

      def download_bottle(url, path)
        is_ok = system("curl", "-fsSL", "--proto", "=https", "--retry", "5", "--retry-all-errors", "--retry-delay", "5", "-A", PUBLIC_USER_AGENT,
                       "-H", "Authorization: Bearer #{GHCR_ANONYMOUS_TOKEN}", "-o", path, url)
        raise Refusal, "download failed: #{url}" unless is_ok
      end

      private

      def brew!(*list_of_words)
        output, status = Open3.capture2e(BREW_ENV, "brew", *list_of_words)
        raise Refusal, "brew #{list_of_words.join(" ")} failed:\n#{output}" unless status.success?
        output
      end
    end

    # Installs each locked dependency from its locked bottle; perform raises
    # Refusal on the first one that cannot be.
    class InstallLockedHomebrewDependencies
      def initialize(lock:, homebrew:, work_dir:, output: $stdout, only_formula: nil)
        @lock = lock
        @only_formula = only_formula
        @homebrew = homebrew
        @work_dir = work_dir
        @output = output
      end

      def perform
        host_tag = @homebrew.bottle_platform
        list_of_pins = @lock.fetch("list_of_homebrew_dependencies")
        if @only_formula
          list_of_pins = list_of_pins.select { |pin| pin["formula"] == @only_formula }
          raise Refusal, "toolchain.lock.json has no Homebrew dependency #{@only_formula}" if list_of_pins.empty?
        end
        commit = @lock["homebrew_core_commit"]
        raise Refusal, "invalid Homebrew core commit" unless /\A[a-f0-9]{40}\z/.match?(commit.to_s)
        list_of_bottles = list_of_pins.map { |pin| select_bottle(pin, commit, host_tag) }
        list_of_bottles.each { |bottle| download_and_check(bottle) }
        list_of_bottles.each { |bottle| install_one(bottle) }
        self
      end

      private

      Bottle = Struct.new(:name, :version, :tag, :sha256, :url, :path)

      def select_bottle(pin, commit, host_tag)
        name = pin.fetch("formula")
        pkg_version = pin.fetch("pkg_version")
        source = @homebrew.formula_source(commit, name)
        unless Digest::SHA256.hexdigest(source) == pin["formula_sha256"]
          raise Refusal, "#{name} formula sha256 differs from the lock"
        end
        # Only the verified bottle block supplies platform hashes. Ignore
        # source tarballs, patches and the manifest hash in the same file.
        block = source[/^  bottle do\n(.*?)^  end$/m, 1].to_s
        files = block.scan(/^    sha256 (?:cellar: :\w+,\s+)?(arm64_\w+): +"([a-f0-9]{64})"$/).to_h
        tag = Tooling.bottle_tag_for(files.keys, host_tag)
        raise Refusal, "toolchain.lock.json has no #{name} bottle for #{host_tag}" unless tag
        sha256 = files.fetch(tag)
        unless pin.dig("bottle_sha256", tag) == sha256
          raise Refusal, "#{name} #{tag} bottle sha256 differs from the pinned formula"
        end
        url = "https://ghcr.io/v2/#{pin.fetch("ghcr_repository")}/blobs/sha256:#{sha256}"
        path = File.join(@work_dir, "#{name}--#{pkg_version}.#{tag}.bottle.tar.gz")
        Bottle.new(name, pkg_version, tag, sha256, url, path)
      end

      def download_and_check(bottle)
        @homebrew.download_bottle(bottle.url, bottle.path)
        actual = Digest::SHA256.file(bottle.path).hexdigest if File.file?(bottle.path)
        unless actual == bottle.sha256
          FileUtils.rm_f(bottle.path)
          raise Refusal, "#{bottle.name} bottle sha256 is #{actual.inspect}, lock says #{bottle.sha256}; deleted it"
        end
        unless @homebrew.contains_formula?(bottle.path, bottle.name, bottle.version)
          raise Refusal, "#{bottle.name} bottle lacks the #{bottle.version} formula"
        end
      end

      # `brew reinstall` reads the path of a bottle file as a tap name, and
      # `brew install` keeps a version that is already there. Removing the keg
      # first makes every pour an install of the verified file.
      def install_one(bottle)
        @homebrew.uninstall(bottle.name) unless @homebrew.list_of_installed_versions(bottle.name).empty?
        @homebrew.install(bottle.path)
        @output.puts("installed #{bottle.name} #{bottle.version} from the #{bottle.tag} bottle #{bottle.sha256[0, 12]}...")
      end
    end

    def self.install_homebrew_dependencies_from(list_of_arguments, homebrew: HomebrewOnThisMachine.new, kit_root: KIT_ROOT, output: $stdout)
      arguments = list_of_arguments.dup
      only_formula = take_option(arguments, "--only")
      raise Refusal, "unexpected arguments: #{arguments.join(" ")}" unless arguments.empty?
      Dir.mktmpdir("amber_game_kit-bottles") do |work_dir|
        InstallLockedHomebrewDependencies.new(lock: toolchain_lock(kit_root), homebrew: homebrew, work_dir: work_dir, output: output,
                                              only_formula: only_formula).perform
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line { AmberGameKit::Tooling.install_homebrew_dependencies_from(ARGV) }
end

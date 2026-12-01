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
# For each dependency, in lock order (each one's own dependencies come first):
# 1. picks the bottle tag Homebrew pours on this Mac (its own, else the newest
#    older macOS tag) and refuses when Homebrew's formula is no longer the
#    locked pkg_version with the locked bottle sha256 for that tag, since
#    Homebrew would then pour other bytes;
# 2. downloads that bottle from ghcr.io by its sha256 and checks the sha256,
#    deleting it and stopping on a mismatch;
# 3. puts it where Homebrew looks for that bottle (`brew --cache`), so
#    Homebrew pours exactly those bytes, and installs (or reinstalls) it; a
#    copy at another version is uninstalled first.
#
# On a developer's Mac that step runs `brew uninstall --ignore-dependencies
# --force` on any other installed version of these formulas (zstd, xz and lz4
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

      def formula(name)
        ToolchainOnThisMachine.new.brew_formula(name)
      end

      # Where Homebrew looks for name's bottle for tag before downloading it.
      def bottle_cache_path(name, tag)
        output = brew!("--cache", "--bottle-tag=#{tag}", name)
        output.strip
      end

      # The installed versions (keg names) of name; empty when none.
      def list_of_installed_versions(name)
        output, status = Open3.capture2e(BREW_ENV, "brew", "list", "--versions", name)
        status.success? ? output.split.drop(1) : []
      end

      def install(name)
        brew!("install", name)
      end

      def reinstall(name)
        brew!("reinstall", name)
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
        list_of_pins.each { |pin| install_one(pin, host_tag) }
        self
      end

      private

      def install_one(pin, host_tag)
        name = pin.fetch("formula")
        pkg_version = pin.fetch("pkg_version")
        tag = Tooling.bottle_tag_for(pin.fetch("bottle_sha256").keys, host_tag)
        raise Refusal, "toolchain.lock.json has no #{name} bottle for #{host_tag}" unless tag
        sha256 = pin.fetch("bottle_sha256").fetch(tag)
        check_homebrew_serves_the_lock(name, pkg_version, tag, sha256, host_tag)
        bottle = File.join(@work_dir, "#{name}--#{pkg_version}.#{tag}.bottle.tar.gz")
        @homebrew.download_bottle("https://ghcr.io/v2/#{pin.fetch("ghcr_repository")}/blobs/sha256:#{sha256}", bottle)
        actual = File.exist?(bottle) ? Digest::SHA256.file(bottle).hexdigest : nil
        unless actual == sha256
          FileUtils.rm_f(bottle)
          raise Refusal, "#{name} bottle sha256 is #{actual.inspect}, lock says #{sha256}; deleted it"
        end
        cache_path = @homebrew.bottle_cache_path(name, tag)
        FileUtils.mkdir_p(File.dirname(cache_path))
        FileUtils.mv(bottle, cache_path)
        list_of_installed = @homebrew.list_of_installed_versions(name)
        @homebrew.uninstall(name) unless list_of_installed.empty? || list_of_installed == [pkg_version]
        list_of_installed == [pkg_version] ? @homebrew.reinstall(name) : @homebrew.install(name)
        @output.puts("installed #{name} #{pkg_version} from the #{tag} bottle #{sha256[0, 12]}...")
      end

      def check_homebrew_serves_the_lock(name, pkg_version, tag, sha256, host_tag)
        formula = @homebrew.formula(name)
        raise Refusal, "Homebrew has no formula #{name}" unless formula
        version = formula.dig("versions", "stable").to_s
        revision = formula["revision"].to_i
        served = revision.zero? ? version : "#{version}_#{revision}"
        list_of_tags = (formula.dig("bottle", "stable", "files") || {}).keys
        served_tag = Tooling.bottle_tag_for(list_of_tags, host_tag)
        served_sha = served_tag && formula.dig("bottle", "stable", "files", served_tag, "sha256")
        return if served == pkg_version && served_tag == tag && served_sha == sha256
        raise Refusal, "Homebrew now serves #{name} #{served} (#{served_tag} bottle #{served_sha.inspect}); " \
                       "toolchain.lock.json pins #{pkg_version} (#{tag} bottle #{sha256}). Move the lock to it after review."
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

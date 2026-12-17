# Measures crystal_alpha.poured_keg_sha256 for toolchain.lock.json: the
# sha256 of the compiler binary, the bin/crystal-alpha wrapper and the
# standard library tree as Homebrew pours the locked bottle. build_mac_app.rb
# refuses a keg whose files differ (ResolveCompilerKeg).
#
#   gh release download agent-crystal-<version> -R crimson-knight/homebrew-agent-crystal -p '*arm64_tahoe*' -O bottle.tar.gz
#   /usr/bin/ruby tooling/record_poured_keg_sha256.rb --bottle bottle.tar.gz --tag arm64_tahoe
#
# The bottle must match the lock's bottle_sha256 for the tag. Homebrew
# rewrites a bottle as it pours it (the compiler's link to libLLVM, the
# wrapper's paths, the standard library's placeholders) and signs the
# compiler again, so the poured files cannot be hashed from the tarball. This
# tool unpacks the bottle into a scratch folder and runs Homebrew's own
# relocation on it (`brew ruby`, the code `brew install` pours with), under
# the Homebrew prefix the lock names, without installing anything. Run it on
# an Apple silicon Mac with Homebrew at /opt/homebrew, and paste the printed
# entry into crystal_alpha.poured_keg_sha256 under the tag.
require_relative "kit_tooling"
require "fileutils"
require "tmpdir"

module AmberGameKit
  module Tooling
    class RecordPouredKegSha256
      DEFAULT_HOMEBREW_PREFIX = "/opt/homebrew".freeze

      # Homebrew's pour, minus the install: relocate the Mach-O linkage (and
      # sign again), then replace the placeholders in the files the bottle
      # lists as changed. Keg.new refuses a folder outside the Cellar, so the
      # keg object is built around the scratch folder directly.
      RELOCATE_KEG = <<~RUBY.freeze
        path = Pathname(ARGV.fetch(0))
        keg = Keg.allocate
        keg.instance_variable_set(:@path, path)
        keg.instance_variable_set(:@name, path.parent.basename.to_s)
        tab = Tab.for_keg(keg)
        relocation = keg.send(:prepare_relocation_to_locations).freeze
        keg.relocate_dynamic_linkage(relocation)
        keg.replace_text_in_files(relocation, files: tab.changed_files)
      RUBY

      def initialize(bottle_path:, bottle_tag:, pin:, brew: "brew")
        @bottle_path = bottle_path
        @bottle_tag = bottle_tag
        @pin = pin
        @brew = brew
      end

      # Answers the poured_keg_sha256 entry for the tag.
      def perform
        refuse_unlocked_bottle
        refuse_other_homebrew_prefix
        Dir.mktmpdir("poured-keg") do |scratch|
          run("tar", "-xzf", @bottle_path, "-C", scratch)
          keg_path = File.join(scratch, formula_name, @pin.fetch("pkg_version"))
          raise Refusal, "the bottle holds no #{formula_name}/#{@pin.fetch("pkg_version")} keg" unless File.directory?(keg_path)
          run(@brew, "ruby", "-e", RELOCATE_KEG, keg_path, env: { "HOMEBREW_NO_AUTO_UPDATE" => "1" })
          {
            "homebrew_prefix" => homebrew_prefix,
            "compiler_binary" => Digest::SHA256.file(File.join(keg_path, "libexec", "#{formula_name}-bin")).hexdigest,
            "wrapper" => Digest::SHA256.file(File.join(keg_path, "bin", "crystal-alpha")).hexdigest,
            "stdlib_tree" => Tooling.tree_sha256(File.join(keg_path, "share", formula_name, "src")),
          }
        end
      end

      private

      def formula_name
        @pin.fetch("formula").split("/").last
      end

      def homebrew_prefix
        (@pin["poured_keg_sha256"] || {}).fetch(@bottle_tag, {}).fetch("homebrew_prefix", DEFAULT_HOMEBREW_PREFIX)
      end

      def refuse_unlocked_bottle
        locked = @pin.fetch("bottle_sha256", {})[@bottle_tag]
        raise Refusal, "toolchain.lock.json has no crystal_alpha bottle_sha256 for #{@bottle_tag}" unless locked
        actual = Digest::SHA256.file(@bottle_path).hexdigest
        raise Refusal, "#{@bottle_path} has sha256 #{actual}; the lock's #{@bottle_tag} bottle is #{locked}" unless actual == locked
      end

      def refuse_other_homebrew_prefix
        prefix = run(@brew, "--prefix").strip
        return if prefix == homebrew_prefix
        raise Refusal, "Homebrew here is at #{prefix}; the pins are for a keg poured under #{homebrew_prefix}"
      end

      def run(*list_of_words, env: {})
        output, status = Open3.capture2e(env, *list_of_words)
        raise Refusal, "#{list_of_words.first(2).join(" ")} failed:\n#{output}" unless status.success?
        output
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    bottle_path = AmberGameKit::Tooling.take_option(arguments, "--bottle") or raise AmberGameKit::Tooling::Refusal, "give --bottle FILE"
    bottle_tag = AmberGameKit::Tooling.take_option(arguments, "--tag", "arm64_tahoe")
    pin = AmberGameKit::Tooling.toolchain_lock(AmberGameKit::Tooling::KIT_ROOT).fetch("crystal_alpha")
    entry = AmberGameKit::Tooling::RecordPouredKegSha256.new(bottle_path: bottle_path, bottle_tag: bottle_tag, pin: pin).perform
    puts JSON.pretty_generate(bottle_tag => entry)
  end
end

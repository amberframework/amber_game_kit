#!/usr/bin/ruby
# Links build/relay-linux-amd64.o (from crystal-alpha --cross-compile
# --target x86_64-linux-musl --static) into a static Linux binary against the
# verified Alpine libraries in build/sysroot, with the linker
# toolchain.lock.json pins (ld.lld from the locked lld@21 keg, checked by its
# version line). Before linking it hashes the sysroot's files again and
# refuses a sysroot whose tree sha256 or receipt does not match the lock.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/link_linux_relay.rb [--game-root DIR]
require_relative "kit_tooling"
require_relative "fetch_linux_sysroot"
require_relative "verify_toolchain"
require "open3"

module AmberGameKit
  module Tooling
    # Runs the pinned linker. Specs pass a fake runner.
    class LinkerRunner
      def opt_keg(formula_name)
        ToolchainOnThisMachine.new.opt_keg(formula_name)
      end

      def version_line(linker)
        output, status = Open3.capture2e(linker, "--version")
        status.success? ? output.lines.first.to_s.strip : nil
      rescue SystemCallError
        nil
      end

      def link(list_of_words)
        system(*list_of_words)
      end
    end

    # The pinned linker's path, once its keg is the locked one and it prints
    # the locked version line.
    def self.pinned_linux_linker(lock, runner)
      pin = lock.fetch("linux_sysroot").fetch("linker")
      formula = pin.fetch("formula")
      locked = lock.fetch("list_of_homebrew_dependencies").find { |dependency| dependency["formula"] == formula }
      raise Refusal, "toolchain.lock.json pins no Homebrew dependency #{formula} for the linker" unless locked
      keg = runner.opt_keg(formula)
      unless keg && File.basename(keg) == locked.fetch("pkg_version")
        raise Refusal, "the linker keg #{formula} is #{keg.inspect}, lock says #{locked["pkg_version"]} (run install_homebrew_dependencies.rb --only #{formula})"
      end
      linker = File.join(keg, pin.fetch("executable"))
      raise Refusal, "the pinned linker #{linker} is missing" unless File.exist?(linker)
      printed = runner.version_line(linker)
      raise Refusal, "#{linker} --version printed #{printed.inspect}, lock says #{pin["version_line"].inspect}" unless printed == pin.fetch("version_line")
      linker
    end

    class LinkLinuxRelay
      def initialize(game_root:, lock:, runner: LinkerRunner.new)
        @game_root = game_root
        @lock = lock
        @runner = runner
      end

      def perform
        sysroot = File.join(@game_root, "build", "sysroot")
        if (mismatch = Tooling.sysroot_mismatch(sysroot, @lock))
          raise Refusal, "#{sysroot} does not match toolchain.lock.json linux_sysroot: #{mismatch} (run fetch_linux_sysroot.rb)"
        end
        object = File.join(@game_root, "build", "relay-linux-amd64.o")
        raise Refusal, "missing #{object} (run build_linux_relay.rb)" unless File.exist?(object)
        linker = Tooling.pinned_linux_linker(@lock, @runner)
        @runner.link(command(linker, sysroot, object)) or raise Refusal, "link failed"
        File.join(@game_root, "build", "relay-linux-amd64")
      end

      private

      def command(linker, sysroot, object)
        sys = File.join(sysroot, "usr", "lib")
        gcc = File.join(sysroot, @lock.fetch("linux_sysroot").fetch("gcc_library_dir"))
        raise Refusal, "the sysroot has no #{gcc}" unless File.directory?(gcc)
        [linker, "-static", "--eh-frame-hdr", "-m", "elf_x86_64", "-o", File.join(@game_root, "build", "relay-linux-amd64"),
         File.join(sys, "crt1.o"), File.join(sys, "crti.o"), File.join(gcc, "crtbeginT.o"),
         object, "-L#{sys}", "-L#{gcc}", "-lgc", "--start-group", "-lgcc", "-lgcc_eh", "-lc", "--end-group",
         File.join(gcc, "crtend.o"), File.join(sys, "crtn.o")]
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    game_root = AmberGameKit::Tooling.take_game_root(ARGV.dup)
    out = AmberGameKit::Tooling::LinkLinuxRelay.new(game_root: game_root, lock: AmberGameKit::Tooling.toolchain_lock).perform
    system("file", out)
  end
end

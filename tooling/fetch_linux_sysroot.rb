#!/usr/bin/ruby
# Fetches the static x86_64-musl C libraries the relay links against (musl,
# Boehm GC, libgcc from Alpine 3.22) into build/sysroot. Every package is the
# exact .apk file toolchain.lock.json names (linux_sysroot.list_of_packages):
# its sha256 is checked before anything reads it, a mismatch deletes it and
# stops, and the control segment's datahash (SHA-256 of the file tree) is
# checked again as a second layer. The sysroot is rebuilt from scratch, and a
# receipt records what it holds, so link_linux_relay.rb links only a sysroot
# that matches the lock.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/fetch_linux_sysroot.rb [--game-root DIR]
require "zlib"
require "digest"
require "stringio"
require "fileutils"
require "open3"
require_relative "kit_tooling"

module AmberGameKit
  module Tooling
    RECEIPT_NAME = "sysroot_receipt.json".freeze

    # Downloads over https only, with the public contact in the User-Agent.
    class SysrootDownloader
      def download(url, path)
        is_ok = system("curl", "-fsS", "--proto", "=https", "--retry", "3", "-A", PUBLIC_USER_AGENT, "-o", path, url)
        raise Refusal, "download failed: #{url}" unless is_ok
      end
    end

    # The receipt a sysroot needs before link_linux_relay.rb links against
    # it: the exact package files and sha256s the lock names.
    def self.sysroot_matches_lock?(sysroot_dir, lock)
      receipt_path = File.join(sysroot_dir, RECEIPT_NAME)
      return false unless File.exist?(receipt_path)
      receipt = JSON.parse(File.read(receipt_path)) rescue {}
      expected = lock.fetch("linux_sysroot").fetch("list_of_packages").map { |package| [package.fetch("file"), package.fetch("sha256")] }.to_h
      receipt["sha256_by_file"] == expected
    end

    # Builds build/sysroot from the locked Alpine packages; perform raises
    # Refusal on the first package that does not match.
    class FetchPinnedLinuxSysroot
      def initialize(lock:, game_root:, downloader: SysrootDownloader.new, output: $stdout)
        @pin = lock.fetch("linux_sysroot")
        @lock = lock
        @apk_dir = File.join(game_root, "build", "apk")
        @sysroot_dir = File.join(game_root, "build", "sysroot")
        @downloader = downloader
        @output = output
      end

      def perform
        if Tooling.sysroot_matches_lock?(@sysroot_dir, @lock)
          @output.puts("have the locked sysroot (#{@sysroot_dir})")
          return self
        end
        FileUtils.mkdir_p(@apk_dir)
        list_of_packages = @pin.fetch("list_of_packages")
        list_of_packages.each { |package| check_pinned(package) }
        list_of_verified = list_of_packages.map { |package| [package, fetch_verified(package)] }
        staging = "#{@sysroot_dir}.staging"
        FileUtils.rm_rf(staging)
        FileUtils.mkdir_p(staging)
        list_of_verified.each { |package, bytes| extract(package, bytes, staging) }
        File.write(File.join(staging, RECEIPT_NAME), JSON.pretty_generate(
          "mirror" => @pin.fetch("mirror"),
          "sha256_by_file" => list_of_packages.map { |package| [package["file"], package["sha256"]] }.to_h
        ) + "\n")
        FileUtils.rm_rf(@sysroot_dir)
        FileUtils.mv(staging, @sysroot_dir)
        self
      end

      private

      def check_pinned(package)
        file = package["file"].to_s
        raise Refusal, "toolchain.lock.json linux_sysroot package #{file.inspect} is not an exact .apk file name" unless file =~ /\A[a-z0-9._+-]+-\d[^\/]*-r\d+\.apk\z/
        raise Refusal, "toolchain.lock.json linux_sysroot #{file} sha256 is not 64 hex characters" unless package["sha256"].to_s =~ /\A[0-9a-f]{64}\z/
      end

      # The package's bytes once their sha256 matches the lock; a cached copy
      # that does not match is fetched again, and a download that does not
      # match is deleted.
      def fetch_verified(package)
        path = File.join(@apk_dir, package.fetch("file"))
        return File.binread(path) if File.exist?(path) && Digest::SHA256.file(path).hexdigest == package["sha256"]
        FileUtils.rm_f(path)
        @downloader.download("#{@pin.fetch("mirror")}/#{package["file"]}", path)
        actual = File.exist?(path) ? Digest::SHA256.file(path).hexdigest : nil
        unless actual == package["sha256"]
          FileUtils.rm_f(path)
          raise Refusal, "#{package["file"]} sha256 #{actual.inspect} does not match the lock's #{package["sha256"]}; the download was deleted"
        end
        File.binread(path)
      end

      def extract(package, bytes, staging)
        file = package["file"]
        list_of_members = Tooling.gzip_members(bytes)
        control, data = list_of_members.length == 3 ? list_of_members[1, 2] : list_of_members[0, 2]
        raise Refusal, "#{file}: not an .apk (no control and data segments)" unless control && data
        pkginfo = Zlib::GzipReader.new(StringIO.new(control)).read
        datahash = pkginfo[/^datahash = ([0-9a-f]{64})/, 1] or raise Refusal, "#{file}: no datahash"
        raise Refusal, "#{file}: data sha256 does not match its datahash" unless Digest::SHA256.hexdigest(data) == datahash
        _output, status = Open3.capture2("tar", "-xzf", "-", "-C", staging, stdin_data: data, binmode: true)
        raise Refusal, "#{file}: extract failed" unless status.success?
        @output.puts("verified #{file} (sha256 #{package["sha256"][0, 12]}..., data #{datahash[0, 12]}...)")
      end
    end

    # Splits an .apk into its gzip members: [signature, control, data].
    def self.gzip_members(bytes)
      list_of_members = []
      io = StringIO.new(bytes)
      until io.eof?
        start = io.pos
        gzip = Zlib::GzipReader.new(io)
        gzip.read
        rest = gzip.unused
        gzip.finish
        io.pos = rest ? io.pos - rest.bytesize : io.pos
        list_of_members << bytes.byteslice(start, io.pos - start)
      end
      list_of_members
    rescue Zlib::Error => error
      raise Refusal, "not a gzip stream: #{error.message}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    game_root = AmberGameKit::Tooling.take_game_root(ARGV.dup)
    AmberGameKit::Tooling::FetchPinnedLinuxSysroot.new(lock: AmberGameKit::Tooling.toolchain_lock, game_root: game_root).perform
  end
end

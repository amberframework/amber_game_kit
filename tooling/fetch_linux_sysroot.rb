#!/usr/bin/ruby
# Fetches the static x86_64-musl C libraries the relay links against (musl,
# Boehm GC, libgcc from Alpine 3.22) into build/sysroot. Every package is the
# exact .apk file toolchain.lock.json names (linux_sysroot.list_of_packages),
# fetched from each of linux_sysroot.list_of_sources in turn (the kit's own
# release toolchain-linux-sysroot-1 first, Alpine's mirror second, since
# Alpine keeps only the newest build of a package): its sha256 is checked
# before anything reads it, and a mismatch deletes it and tries the next
# source. The control segment's datahash (SHA-256 of the file tree) is checked
# again as a second layer. The sysroot is rebuilt from scratch and must hash
# to linux_sysroot.tree_sha256; link_linux_relay.rb rehashes it against the
# lock before every link, so a sysroot edited after the fetch is refused.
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

    # Downloads over https only (redirects too: GitHub serves release assets
    # through one), with the public contact in the User-Agent.
    class SysrootDownloader
      def download(url, path)
        is_ok = system("curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--retry", "5", "--retry-all-errors", "--retry-delay", "5", "-A", PUBLIC_USER_AGENT, "-o", path, url)
        raise Refusal, "download failed: #{url}" unless is_ok
      end
    end

    # Why a sysroot may not be linked against, or nil when it matches the
    # lock: its receipt names the locked package files and sha256s, and its
    # files, hashed again now, give the locked tree sha256 (the receipt alone
    # is not trusted).
    def self.sysroot_mismatch(sysroot_dir, lock)
      receipt_path = File.join(sysroot_dir, RECEIPT_NAME)
      return "#{sysroot_dir} has no #{RECEIPT_NAME}" unless File.exist?(receipt_path)
      receipt = JSON.parse(File.read(receipt_path)) rescue {}
      pin = lock.fetch("linux_sysroot")
      expected = pin.fetch("list_of_packages").map { |package| [package.fetch("file"), package.fetch("sha256")] }.to_h
      return "#{sysroot_dir} was built from other packages than the lock names" unless receipt["sha256_by_file"] == expected
      actual_tree = tree_sha256(sysroot_dir, [RECEIPT_NAME])
      return nil if actual_tree == pin.fetch("tree_sha256")
      "#{sysroot_dir} hashes to tree sha256 #{actual_tree}, lock says #{pin["tree_sha256"]} (changed after it was fetched)"
    end

    def self.sysroot_matches_lock?(sysroot_dir, lock)
      sysroot_mismatch(sysroot_dir, lock).nil?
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
        check_sources
        list_of_packages.each { |package| check_pinned(package) }
        list_of_verified = list_of_packages.map { |package| [package, fetch_verified(package)] }
        staging = "#{@sysroot_dir}.staging"
        FileUtils.rm_rf(staging)
        FileUtils.mkdir_p(staging)
        list_of_verified.each { |package, bytes| extract(package, bytes, staging) }
        tree = Tooling.tree_sha256(staging)
        unless tree == @pin["tree_sha256"]
          FileUtils.rm_rf(staging)
          raise Refusal, "the unpacked sysroot hashes to tree sha256 #{tree}, toolchain.lock.json linux_sysroot.tree_sha256 is #{@pin["tree_sha256"].inspect}"
        end
        File.write(File.join(staging, RECEIPT_NAME), JSON.pretty_generate(
          "list_of_sources" => @pin.fetch("list_of_sources"),
          "sha256_by_file" => list_of_packages.map { |package| [package["file"], package["sha256"]] }.to_h,
          "tree_sha256" => tree
        ) + "\n")
        FileUtils.rm_rf(@sysroot_dir)
        FileUtils.mv(staging, @sysroot_dir)
        self
      end

      private

      def check_sources
        list_of_sources = @pin["list_of_sources"]
        raise Refusal, "toolchain.lock.json linux_sysroot.list_of_sources is empty" unless list_of_sources.is_a?(Array) && !list_of_sources.empty?
        list_of_sources.each do |source|
          raise Refusal, "toolchain.lock.json linux_sysroot source #{source.inspect} is not an https URL" unless source.to_s.start_with?("https://")
        end
        raise Refusal, "toolchain.lock.json linux_sysroot.tree_sha256 is not 64 hex characters" unless @pin["tree_sha256"].to_s =~ /\A[0-9a-f]{64}\z/
      end

      def check_pinned(package)
        file = package["file"].to_s
        raise Refusal, "toolchain.lock.json linux_sysroot package #{file.inspect} is not an exact .apk file name" unless file =~ /\A[a-z0-9._+-]+-\d[^\/]*-r\d+\.apk\z/
        raise Refusal, "toolchain.lock.json linux_sysroot #{file} sha256 is not 64 hex characters" unless package["sha256"].to_s =~ /\A[0-9a-f]{64}\z/
      end

      # The package's bytes once their sha256 matches the lock; a cached copy
      # that does not match is fetched again, each source in turn, and a
      # download that does not match is deleted before the next source.
      def fetch_verified(package)
        path = File.join(@apk_dir, package.fetch("file"))
        return File.binread(path) if File.exist?(path) && Digest::SHA256.file(path).hexdigest == package["sha256"]
        list_of_misses = []
        @pin.fetch("list_of_sources").each do |source|
          FileUtils.rm_f(path)
          url = "#{source}/#{package["file"]}"
          begin
            @downloader.download(url, path)
          rescue Refusal => error
            list_of_misses << error.message
            next
          end
          actual = File.exist?(path) ? Digest::SHA256.file(path).hexdigest : nil
          return File.binread(path) if actual == package["sha256"]
          FileUtils.rm_f(path)
          list_of_misses << "#{package["file"]} sha256 #{actual.inspect} does not match the lock's #{package["sha256"]}; the download was deleted (#{url})"
        end
        raise Refusal, "no source served #{package["file"]} at the locked sha256: #{list_of_misses.join("; ")}"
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

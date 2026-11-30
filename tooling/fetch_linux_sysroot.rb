#!/usr/bin/ruby
# Fetches the static x86_64-musl C libraries the relay links against (musl,
# Boehm GC, libgcc) from Alpine 3.22 into build/sysroot, verifying every
# package: the APKINDEX checksum (SHA-1 of the control segment) and the
# control segment's datahash (SHA-256 of the file tree).
#
# Used when Docker is unavailable; link_linux_relay.rb links with lld.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/fetch_linux_sysroot.rb [--game-root DIR]
require "zlib"
require "digest"
require "base64"
require "stringio"
require "fileutils"
require "open3"
require_relative "kit_tooling"

ROOT = AmberGameKit::Tooling.take_game_root(ARGV.dup)
APK_DIR = File.join(ROOT, "build", "apk")
SYSROOT = File.join(ROOT, "build", "sysroot")
MIRROR = "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/x86_64"
AGENT = AmberGameKit::Tooling::PUBLIC_USER_AGENT
PACKAGES = %w[musl-dev gc-dev gc-static gcc].freeze

def fetch(url, path)
  return if File.exist?(path)
  system("curl", "-fsS", "--proto", "=https", "-A", AGENT, "-o", path, url) or abort("download failed: #{url}")
end

# Splits an .apk into its gzip members: [signature, control, data].
def gzip_members(bytes)
  members = []
  io = StringIO.new(bytes)
  until io.eof?
    start = io.pos
    gz = Zlib::GzipReader.new(io)
    gz.read
    rest = gz.unused
    gz.finish
    io.pos = rest ? io.pos - rest.bytesize : io.pos
    members << bytes.byteslice(start, io.pos - start)
  end
  members
end

FileUtils.mkdir_p(APK_DIR)
FileUtils.mkdir_p(SYSROOT)
fetch("#{MIRROR}/APKINDEX.tar.gz", File.join(APK_DIR, "APKINDEX.tar.gz"))
system("tar", "-xzf", File.join(APK_DIR, "APKINDEX.tar.gz"), "-C", APK_DIR, "APKINDEX") or abort("bad APKINDEX")
index = File.read(File.join(APK_DIR, "APKINDEX")).split("\n\n").map { |block| block.lines.map { |line| line.chomp.split(":", 2) }.to_h }

PACKAGES.each do |name|
  entry = index.find { |candidate| candidate["P"] == name } or abort("#{name} not in index")
  file = "#{name}-#{entry["V"]}.apk"
  path = File.join(APK_DIR, file)
  fetch("#{MIRROR}/#{file}", path)
  bytes = File.binread(path)
  members = gzip_members(bytes)
  control, data = members.length == 3 ? members[1, 2] : members[0, 2]
  control_sha1 = "Q1" + Base64.strict_encode64(Digest::SHA1.digest(control))
  abort("#{file}: control checksum #{control_sha1} != index #{entry["C"]}") unless control_sha1 == entry["C"]
  pkginfo = Zlib::GzipReader.new(StringIO.new(control)).read
  datahash = pkginfo[/^datahash = ([0-9a-f]{64})/, 1] or abort("#{file}: no datahash")
  abort("#{file}: data sha256 mismatch") unless Digest::SHA256.hexdigest(data) == datahash
  _out, status = Open3.capture2("tar", "-xzf", "-", "-C", SYSROOT, stdin_data: data, binmode: true)
  abort("#{file}: extract failed") unless status.success?
  puts "verified #{file} (#{entry["C"]}, data #{datahash[0, 12]}...)"
end

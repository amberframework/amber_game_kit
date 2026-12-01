require_relative "spec_helper"
require_relative "../fetch_linux_sysroot"
require_relative "../link_linux_relay"
require "zlib"

# Serves each URL from bytes in memory, as if it were downloaded.
class MemorySysrootDownloader
  attr_reader :list_of_urls
  attr_accessor :bytes_by_url

  def initialize(bytes_by_url)
    @bytes_by_url = bytes_by_url
    @list_of_urls = []
  end

  # A URL with no bytes answers like a 404: SysrootDownloader raises Refusal.
  def download(url, path)
    @list_of_urls << url
    raise AmberGameKit::Tooling::Refusal, "download failed: #{url}" unless @bytes_by_url.key?(url)
    File.binwrite(path, @bytes_by_url.fetch(url))
  end
end

# Answers a version line and records each link instead of running lld.
class FakeLinkerRunner
  attr_accessor :printed_version_line, :keg_by_formula
  attr_reader :list_of_links

  def initialize(printed_version_line, keg_by_formula)
    @printed_version_line = printed_version_line
    @keg_by_formula = keg_by_formula
    @list_of_links = []
  end

  def opt_keg(formula_name)
    @keg_by_formula[formula_name]
  end

  def version_line(_linker)
    @printed_version_line
  end

  def link(list_of_words)
    @list_of_links << list_of_words
    true
  end
end

describe "the Linux relay sysroot" do
  include ToolingSpecHelper

  SYSROOT_SPEC_RELEASE = "https://github.test/amberframework/amber_game_kit/releases/download/toolchain-linux-sysroot-1".freeze
  SYSROOT_SPEC_MIRROR = "https://mirror.test/alpine/v3.22/main/x86_64".freeze
  SYSROOT_SPEC_GCC_DIR = "usr/lib/gcc/x86_64-alpine-linux-musl/14.2.0".freeze

  before do
    @dir = Dir.mktmpdir
    @game = File.join(@dir, "game")
    musl_files = { "usr/lib/crt1.o" => "crt1", "usr/lib/libc.a" => "libc" }
    gcc_files = { "#{SYSROOT_SPEC_GCC_DIR}/crtbeginT.o" => "crtbegin", "#{SYSROOT_SPEC_GCC_DIR}/libgcc.a" => "libgcc" }
    @musl = fake_apk("musl", musl_files)
    @gcc = fake_apk("gcc", gcc_files)
    expected_tree = File.join(@dir, "expected-sysroot")
    musl_files.merge(gcc_files).each { |path, content| write_file(File.join(expected_tree, path), content) }
    @lock = {
      "linux_sysroot" => {
        "list_of_sources" => [SYSROOT_SPEC_RELEASE, SYSROOT_SPEC_MIRROR],
        "tree_sha256" => AmberGameKit::Tooling.tree_sha256(expected_tree),
        "list_of_packages" => [
          { "file" => "musl-dev-1.2.5-r13.apk", "sha256" => Digest::SHA256.hexdigest(@musl) },
          { "file" => "gcc-14.2.0-r6.apk", "sha256" => Digest::SHA256.hexdigest(@gcc) },
        ],
        "gcc_library_dir" => SYSROOT_SPEC_GCC_DIR,
        "linker" => { "formula" => "lld@21", "executable" => "bin/ld.lld", "version_line" => "Homebrew LLD 21.1.8 (pinned)" },
      },
      "list_of_homebrew_dependencies" => [{ "formula" => "lld@21", "pkg_version" => "21.1.8_1" }],
    }
    @downloader = MemorySysrootDownloader.new("#{SYSROOT_SPEC_RELEASE}/musl-dev-1.2.5-r13.apk" => @musl, "#{SYSROOT_SPEC_RELEASE}/gcc-14.2.0-r6.apk" => @gcc,
                                              "#{SYSROOT_SPEC_MIRROR}/musl-dev-1.2.5-r13.apk" => @musl, "#{SYSROOT_SPEC_MIRROR}/gcc-14.2.0-r6.apk" => @gcc)
    @lld_keg = File.join(@dir, "Cellar", "lld@21", "21.1.8_1")
    write_script(File.join(@lld_keg, "bin"), "ld.lld", "unused")
    @runner = FakeLinkerRunner.new("Homebrew LLD 21.1.8 (pinned)", "lld@21" => @lld_keg)
  end

  after { FileUtils.rm_rf(@dir) }

  # An .apk as Alpine builds one: a gzip control segment whose .PKGINFO holds
  # the data segment's datahash, then the gzip data segment (a tar of files).
  def fake_apk(name, content_by_path)
    tree = File.join(@dir, "tree-#{name}")
    content_by_path.each { |path, content| write_file(File.join(tree, path), content) }
    tar, status = Open3.capture2("tar", "-cf", "-", "-C", tree, ".", binmode: true)
    raise "tar failed" unless status.success?
    data = gzip(tar)
    pkginfo = "pkgname = #{name}\ndatahash = #{Digest::SHA256.hexdigest(data)}\n"
    gzip(pkginfo) + data
  end

  # One gzip member, unpadded, as abuild writes each .apk segment.
  def gzip(bytes)
    io = StringIO.new(+"".b)
    writer = Zlib::GzipWriter.new(io)
    writer.write(bytes)
    writer.finish
    io.string.b
  end

  def fetch
    AmberGameKit::Tooling::FetchPinnedLinuxSysroot.new(lock: @lock, game_root: @game, downloader: @downloader, output: StringIO.new).perform
  end

  def link
    write_file(File.join(@game, "build", "relay-linux-amd64.o"), "object")
    AmberGameKit::Tooling::LinkLinuxRelay.new(game_root: @game, lock: @lock, runner: @runner).perform
  end

  it "fetches each locked .apk by its exact name from the kit's release, checks its sha256 and unpacks it" do
    fetch
    assert_equal ["#{SYSROOT_SPEC_RELEASE}/musl-dev-1.2.5-r13.apk", "#{SYSROOT_SPEC_RELEASE}/gcc-14.2.0-r6.apk"], @downloader.list_of_urls
    assert_equal "libgcc", File.read(File.join(@game, "build", "sysroot", SYSROOT_SPEC_GCC_DIR, "libgcc.a"))
    assert AmberGameKit::Tooling.sysroot_matches_lock?(File.join(@game, "build", "sysroot"), @lock)
    fetch
    assert_equal 2, @downloader.list_of_urls.size, "a sysroot that matches the lock is kept"
  end

  it "falls back to Alpine's mirror when the release does not serve a package, checked by the same sha256" do
    @downloader.bytes_by_url.delete("#{SYSROOT_SPEC_RELEASE}/gcc-14.2.0-r6.apk")
    fetch
    assert_equal ["#{SYSROOT_SPEC_RELEASE}/gcc-14.2.0-r6.apk", "#{SYSROOT_SPEC_MIRROR}/gcc-14.2.0-r6.apk"], @downloader.list_of_urls.last(2)
    assert AmberGameKit::Tooling.sysroot_matches_lock?(File.join(@game, "build", "sysroot"), @lock)
  end

  it "falls back past a source that serves other bytes, deleting them" do
    @downloader.bytes_by_url["#{SYSROOT_SPEC_RELEASE}/musl-dev-1.2.5-r13.apk"] = "tampered"
    fetch
    assert_includes @downloader.list_of_urls, "#{SYSROOT_SPEC_MIRROR}/musl-dev-1.2.5-r13.apk"
    assert_equal @lock["linux_sysroot"]["list_of_packages"][0]["sha256"], Digest::SHA256.file(File.join(@game, "build", "apk", "musl-dev-1.2.5-r13.apk")).hexdigest
  end

  it "refuses a source that is not https" do
    @lock["linux_sysroot"]["list_of_sources"] << "http://mirror.test/alpine"
    assert_match(%r{source "http://mirror.test/alpine" is not an https URL}, assert_raises(AmberGameKit::Tooling::Refusal) { fetch }.message)
    assert_empty @downloader.list_of_urls
  end

  it "refuses an unpacked sysroot whose tree differs from the lock and keeps none" do
    @lock["linux_sysroot"]["tree_sha256"] = "0" * 64
    assert_match(/the unpacked sysroot hashes to tree sha256 \h{64}, toolchain.lock.json linux_sysroot.tree_sha256 is "0{64}"/,
                 assert_raises(AmberGameKit::Tooling::Refusal) { fetch }.message)
    refute File.exist?(File.join(@game, "build", "sysroot"))
    refute File.exist?(File.join(@game, "build", "sysroot.staging"))
  end

  it "refuses to link against a sysroot changed after the fetch although its receipt matches, and the next fetch rebuilds it" do
    fetch
    write_file(File.join(@game, "build", "sysroot", SYSROOT_SPEC_GCC_DIR, "libgcc.a"), "swapped libgcc")
    message = assert_raises(AmberGameKit::Tooling::Refusal) { link }.message
    assert_match(/hashes to tree sha256 \h{64}, lock says \h{64} \(changed after it was fetched\)/, message)
    assert_empty @runner.list_of_links
    fetch
    assert_equal "libgcc", File.read(File.join(@game, "build", "sysroot", SYSROOT_SPEC_GCC_DIR, "libgcc.a"))
    link
    assert_equal 1, @runner.list_of_links.size
  end

  it "deletes a download whose sha256 differs from the lock at every source and builds no sysroot" do
    @downloader.bytes_by_url["#{SYSROOT_SPEC_RELEASE}/gcc-14.2.0-r6.apk"] = fake_apk("gcc", "#{SYSROOT_SPEC_GCC_DIR}/libgcc.a" => "a newer libgcc")
    @downloader.bytes_by_url["#{SYSROOT_SPEC_MIRROR}/gcc-14.2.0-r6.apk"] = fake_apk("gcc", "#{SYSROOT_SPEC_GCC_DIR}/libgcc.a" => "a newer libgcc")
    message = assert_raises(AmberGameKit::Tooling::Refusal) { fetch }.message
    assert_match(/no source served gcc-14.2.0-r6.apk at the locked sha256/, message)
    assert_match(/gcc-14.2.0-r6.apk sha256 "\h{64}" does not match the lock's \h{64}; the download was deleted \(#{Regexp.escape(SYSROOT_SPEC_MIRROR)}/, message)
    refute File.exist?(File.join(@game, "build", "apk", "gcc-14.2.0-r6.apk"))
    refute File.exist?(File.join(@game, "build", "sysroot"))
  end

  it "fetches again over a cached .apk that no longer matches" do
    write_file(File.join(@game, "build", "apk", "musl-dev-1.2.5-r13.apk"), "changed on disk")
    fetch
    assert_includes @downloader.list_of_urls, "#{SYSROOT_SPEC_RELEASE}/musl-dev-1.2.5-r13.apk"
  end

  it "refuses a lock entry that is not an exact versioned .apk" do
    @lock["linux_sysroot"]["list_of_packages"][0]["file"] = "musl-dev"
    assert_match(/"musl-dev" is not an exact .apk file name/, assert_raises(AmberGameKit::Tooling::Refusal) { fetch }.message)
  end

  it "rebuilds a sysroot whose receipt names other packages" do
    fetch
    @lock["linux_sysroot"]["list_of_packages"].pop
    musl_only_tree = File.join(@dir, "musl-only-sysroot")
    write_file(File.join(musl_only_tree, "usr/lib/crt1.o"), "crt1")
    write_file(File.join(musl_only_tree, "usr/lib/libc.a"), "libc")
    @lock["linux_sysroot"]["tree_sha256"] = AmberGameKit::Tooling.tree_sha256(musl_only_tree)
    fetch
    refute File.exist?(File.join(@game, "build", "sysroot", SYSROOT_SPEC_GCC_DIR, "libgcc.a"))
  end

  it "links with the pinned linker against the locked sysroot" do
    fetch
    out = link
    assert_equal File.join(@game, "build", "relay-linux-amd64"), out
    words = @runner.list_of_links.first
    assert_equal File.join(@lld_keg, "bin", "ld.lld"), words.first
    assert_includes words, "-L#{File.join(@game, "build", "sysroot", SYSROOT_SPEC_GCC_DIR)}"
  end

  it "refuses to link with a linker that prints another version" do
    fetch
    @runner.printed_version_line = "Homebrew LLD 23.1.2 (compatible with GNU linkers)"
    assert_match(/ld.lld --version printed "Homebrew LLD 23.1.2/, assert_raises(AmberGameKit::Tooling::Refusal) { link }.message)
    assert_empty @runner.list_of_links
  end

  it "refuses to link with a linker keg other than the locked one" do
    fetch
    @runner.keg_by_formula["lld@21"] = File.join(@dir, "Cellar", "lld@21", "21.1.9")
    assert_match(/the linker keg lld@21 is ".*21\.1\.9", lock says 21\.1\.8_1/, assert_raises(AmberGameKit::Tooling::Refusal) { link }.message)
  end

  it "refuses to link against a sysroot that does not match the lock" do
    FileUtils.mkdir_p(File.join(@game, "build", "sysroot"))
    assert_match(/does not match toolchain.lock.json linux_sysroot/, assert_raises(AmberGameKit::Tooling::Refusal) { link }.message)
  end

  it "locks every sysroot package by exact file and sha256, and the linker" do
    lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))["linux_sysroot"]
    assert_equal %w[musl-dev gc-dev gc-static gcc], lock["list_of_packages"].map { |package| package["file"][/\A(.+?)-\d/, 1] }
    lock["list_of_packages"].each { |package| assert_match(/\A\h{64}\z/, package["sha256"]) }
    assert_equal ["https://github.com/amberframework/amber_game_kit/releases/download/toolchain-linux-sysroot-1",
                  "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/x86_64"], lock["list_of_sources"]
    assert_match(/\A\h{64}\z/, lock["tree_sha256"])
    assert_equal "lld@21", lock["linker"]["formula"]
    whole_lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    assert(whole_lock["list_of_homebrew_dependencies"].any? { |dependency| dependency["formula"] == "lld@21" })
  end
end

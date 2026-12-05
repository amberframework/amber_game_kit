require_relative "spec_helper"
require_relative "../fetch_wasm_toolchain"

# Serves each URL from a local file, as if it were downloaded.
class LocalFileDownloader
  attr_reader :list_of_urls

  def initialize(path_by_url)
    @path_by_url = path_by_url
    @list_of_urls = []
  end

  def download(url, path)
    @list_of_urls << url
    FileUtils.cp(@path_by_url.fetch(url), path)
  end
end

describe "fetch_wasm_toolchain" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    sources = File.join(@dir, "sources")
    write_file(File.join(sources, "wasi-sdk", "bin", "clang"), "clang")
    write_file(File.join(sources, "wasm32-wasi-libs", "libc.a"), "libc")
    @sdk_tarball = File.join(@dir, "wasi-sdk.tar.gz")
    @libs_tarball = File.join(@dir, "libs.tar.gz")
    system("tar", "-czf", @sdk_tarball, "-C", sources, "wasi-sdk") or raise "tar failed"
    system("tar", "-czf", @libs_tarball, "-C", sources, "wasm32-wasi-libs") or raise "tar failed"
    @lock = {
      "toolchain_version" => "test-1",
      "list_of_archives" => [
        { "name" => "wasi_sdk", "version" => "33.0+m", "url" => "https://example.test/wasi-sdk.tar.gz",
          "sha256" => Digest::SHA256.file(@sdk_tarball).hexdigest, "top_folder" => "wasi-sdk", "install_as" => "wasi-sdk" },
        { "name" => "wasm32_libraries", "version" => "1", "url" => "https://example.test/libs.tar.gz",
          "sha256" => Digest::SHA256.file(@libs_tarball).hexdigest, "top_folder" => "wasm32-wasi-libs", "install_as" => "wasm32-wasi-libs" },
      ],
    }
    @downloader = LocalFileDownloader.new("https://example.test/wasi-sdk.tar.gz" => @sdk_tarball, "https://example.test/libs.tar.gz" => @libs_tarball)
    @toolchain = File.join(@dir, "toolchain", "test-1")
  end

  after { FileUtils.rm_rf(@dir) }

  def fetch
    AmberGameKit::Tooling::FetchPinnedToolchain.new(lock: @lock, toolchain_dir: @toolchain, downloader: @downloader, output: StringIO.new).perform
  end

  it "unpacks each verified archive and writes the receipt" do
    fetch
    assert_equal "clang", File.read(File.join(@toolchain, "wasi-sdk", "bin", "clang"))
    assert_equal "libc", File.read(File.join(@toolchain, "wasm32-wasi-libs", "libc.a"))
    receipt = JSON.parse(File.read(File.join(@toolchain, "toolchain_receipt.json")))
    assert_equal @lock["list_of_archives"][0]["sha256"], receipt["sha256_by_name"]["wasi_sdk"]
    assert_equal AmberGameKit::Tooling.tree_sha256(File.join(@toolchain, "wasi-sdk")), receipt["tree_sha256_by_name"]["wasi_sdk"]

    refute File.exist?(File.join(@toolchain, ".downloads", "wasi-sdk.tar.gz"))
    assert_empty fetch.list_of_fetched_names, "a second run fetches nothing"
  end

  it "fails closed on a sha256 mismatch and deletes the download" do
    @lock["list_of_archives"][1]["sha256"] = "a" * 64
    error = assert_raises(AmberGameKit::Tooling::Refusal) { fetch }
    assert_match(/wasm32_libraries sha256 "[0-9a-f]{64}" does not match the lock's a{64}; the download was deleted/, error.message)
    refute File.exist?(File.join(@toolchain, ".downloads", "libs.tar.gz"))
    refute File.exist?(File.join(@toolchain, "wasm32-wasi-libs"))
    receipt = JSON.parse(File.read(File.join(@toolchain, "toolchain_receipt.json")))
    assert_nil receipt["sha256_by_name"]["wasm32_libraries"]
  end

  it "fetches the pinned chrome-headless-shell only when asked, and stops on a sha256 mismatch" do
    shell_sources = File.join(@dir, "shell")
    write_file(File.join(shell_sources, "chrome-headless-shell-mac-arm64", "chrome-headless-shell"), "shell")
    shell_tarball = File.join(@dir, "shell.tar.gz")
    system("tar", "-czf", shell_tarball, "-C", shell_sources, "chrome-headless-shell-mac-arm64") or raise "tar failed"
    @lock["chrome_headless_shell"] = { "version" => "158.0.8127.36", "url" => "https://example.test/shell.tar.gz",
                                       "sha256" => Digest::SHA256.file(shell_tarball).hexdigest,
                                       "top_folder" => "chrome-headless-shell-mac-arm64", "install_as" => "chrome-headless-shell" }
    @downloader = LocalFileDownloader.new("https://example.test/wasi-sdk.tar.gz" => @sdk_tarball, "https://example.test/libs.tar.gz" => @libs_tarball,
                                          "https://example.test/shell.tar.gz" => shell_tarball)
    fetch
    refute_includes @downloader.list_of_urls, "https://example.test/shell.tar.gz"
    with_shell = lambda do
      AmberGameKit::Tooling::FetchPinnedToolchain.new(lock: @lock, toolchain_dir: @toolchain, downloader: @downloader,
                                                      is_with_chrome_headless_shell: true, output: StringIO.new).perform
    end
    with_shell.call
    assert_equal "shell", File.read(File.join(@toolchain, "chrome-headless-shell", "chrome-headless-shell"))
    FileUtils.rm_rf(File.join(@toolchain, "chrome-headless-shell"))
    @lock["chrome_headless_shell"]["sha256"] = "b" * 64
    error = assert_raises(AmberGameKit::Tooling::Refusal) { with_shell.call }
    assert_match(/chrome_headless_shell sha256 "[0-9a-f]{64}" does not match the lock's b{64}; the download was deleted/, error.message)
    refute File.exist?(File.join(@toolchain, "chrome-headless-shell"))
  end

  it "refuses an entry whose url or sha256 the lock has not filled in" do
    @lock["list_of_archives"][0]["sha256"] = "FILL_IN"
    assert_match(/wasi_sdk has no sha256 yet/, assert_raises(AmberGameKit::Tooling::Refusal) { fetch }.message)
    assert_empty @downloader.list_of_urls
  end

  it "refuses a plain http URL in the real downloader" do
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::HttpsDownloader.new.download("http://example.test/x", File.join(@dir, "x")) }
  end

  it "builds the wasm environment from the toolchain directory, binaryen then the WASI SDK first on PATH" do
    FileUtils.mkdir_p(File.join(@toolchain, "binaryen", "bin"))
    FileUtils.mkdir_p(File.join(@toolchain, "wasi-sdk", "bin"))
    env = AmberGameKit::Tooling.wasm_build_env(@toolchain, "/usr/bin")
    assert_equal File.join(@toolchain, "wasi-sdk"), env["WASI_SDK_PATH"]
    assert_equal File.join(@toolchain, "wasm32-wasi-libs"), env["CRYSTAL_LIBRARY_PATH"]
    assert_equal "#{@toolchain}/binaryen/bin:#{@toolchain}/wasi-sdk/bin:/usr/bin", env["PATH"]
  end

  it "exports only the toolchain directory to a GitHub job, never CRYSTAL_LIBRARY_PATH" do
    assert_equal ["AMBER_GAME_KIT_TOOLCHAIN_DIR=#{@toolchain}"], AmberGameKit::Tooling.github_env_lines(@toolchain)
  end

  it "pins every real lock entry with an https URL and a sha256" do
    lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    (lock["list_of_archives"] + [lock["chrome_for_testing"], lock["chrome_headless_shell"]]).each do |entry|
      assert entry["url"].start_with?("https://"), entry["url"]
      assert_match(/\A[0-9a-f]{64}\z/, entry["sha256"])
    end
  end
end

require_relative "spec_helper"
require_relative "../install_homebrew_dependencies"

# Homebrew and ghcr.io in memory: a formula per name, a bottle's bytes per
# URL, and a record of every install, reinstall and uninstall.
class FakeHomebrew
  attr_accessor :bottle_platform, :formula_by_name, :bytes_by_url, :installed_by_name, :cache_dir
  attr_reader :list_of_actions

  def initialize(cache_dir)
    @cache_dir = cache_dir
    @bottle_platform = "arm64_tahoe"
    @formula_by_name = {}
    @bytes_by_url = {}
    @installed_by_name = {}
    @list_of_actions = []
  end

  def formula(name)
    @formula_by_name[name]
  end

  def bottle_cache_path(name, tag)
    File.join(@cache_dir, "downloads", "hash--#{name}.#{tag}.bottle.tar.gz")
  end

  def list_of_installed_versions(name)
    @installed_by_name.fetch(name, [])
  end

  def install(name)
    @list_of_actions << [:install, name]
  end

  def reinstall(name)
    @list_of_actions << [:reinstall, name]
  end

  def uninstall(name)
    @list_of_actions << [:uninstall, name]
  end

  def download_bottle(url, path)
    File.binwrite(path, @bytes_by_url.fetch(url))
  end
end

describe "install_homebrew_dependencies" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @work_dir = File.join(@dir, "work")
    FileUtils.mkdir_p(@work_dir)
    @homebrew = FakeHomebrew.new(File.join(@dir, "cache"))
    @list_of_pins = [pin("lz4", "1.11.1", "lz4 bytes"), pin("llvm@21", "21.1.8_1", "llvm bytes")]
    @lock = { "list_of_homebrew_dependencies" => @list_of_pins }
    @output = StringIO.new
  end

  after { FileUtils.rm_rf(@dir) }

  # A locked dependency whose arm64_tahoe bottle holds bytes, served by the
  # fake ghcr.io and named by the fake Homebrew formula.
  def pin(name, pkg_version, bytes)
    sha256 = Digest::SHA256.hexdigest(bytes)
    repository = "homebrew/core/#{name.sub("@", "/")}"
    @homebrew.bytes_by_url["https://ghcr.io/v2/#{repository}/blobs/sha256:#{sha256}"] = bytes
    version, revision = pkg_version.split("_")
    @homebrew.formula_by_name[name] = { "versions" => { "stable" => version }, "revision" => revision.to_i,
                                        "bottle" => { "stable" => { "files" => { "arm64_tahoe" => { "sha256" => sha256 } } } } }
    { "formula" => name, "pkg_version" => pkg_version, "ghcr_repository" => repository, "bottle_sha256" => { "arm64_tahoe" => sha256 } }
  end

  def install
    AmberGameKit::Tooling::InstallLockedHomebrewDependencies.new(lock: @lock, homebrew: @homebrew, work_dir: @work_dir, output: @output).perform
  end

  it "puts each verified bottle where Homebrew looks for it and installs in lock order" do
    install
    assert_equal [[:install, "lz4"], [:install, "llvm@21"]], @homebrew.list_of_actions
    assert_equal "llvm bytes", File.binread(@homebrew.bottle_cache_path("llvm@21", "arm64_tahoe"))
    assert_match(/installed llvm@21 21\.1\.8_1 from the arm64_tahoe bottle/, @output.string)
  end

  it "reinstalls a dependency already at the locked version and uninstalls one at another version first" do
    @homebrew.installed_by_name = { "lz4" => ["1.11.1"], "llvm@21" => ["21.1.7"] }
    install
    assert_equal [[:reinstall, "lz4"], [:uninstall, "llvm@21"], [:install, "llvm@21"]], @homebrew.list_of_actions
  end

  it "deletes a bottle whose sha256 differs from the lock and installs nothing" do
    url = @homebrew.bytes_by_url.keys.first
    @homebrew.bytes_by_url[url] = "tampered bytes"
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_match(/lz4 bottle sha256 is "#{Digest::SHA256.hexdigest("tampered bytes")}", lock says/, message)
    assert_empty Dir.children(@work_dir)
    assert_empty @homebrew.list_of_actions
  end

  it "refuses when Homebrew now serves another version than the lock" do
    @homebrew.formula_by_name["llvm@21"]["versions"]["stable"] = "21.1.9"
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_match(/Homebrew now serves llvm@21 21\.1\.9_1 .* pins 21\.1\.8_1/, message)
  end

  it "pours the newest older macOS bottle on a Mac newer than the lock names" do
    @homebrew.bottle_platform = "arm64_golden_gate"
    install
    assert_equal "lz4 bytes", File.binread(@homebrew.bottle_cache_path("lz4", "arm64_tahoe"))
  end

  it "installs only the dependency --only names" do
    AmberGameKit::Tooling::InstallLockedHomebrewDependencies.new(lock: @lock, homebrew: @homebrew, work_dir: @work_dir, output: @output,
                                                                 only_formula: "llvm@21").perform
    assert_equal [[:install, "llvm@21"]], @homebrew.list_of_actions
  end

  it "refuses a Mac the lock has no bottle for" do
    @homebrew.bottle_platform = "x86_64_linux"
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_match(/no lz4 bottle for x86_64_linux/, message)
  end

  it "locks every Homebrew dependency of crystal-alpha and minecart with a tahoe and a golden_gate bottle" do
    lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    list_of_names = lock["list_of_homebrew_dependencies"].map { |entry| entry["formula"] }
    assert_equal %w[lz4 xz zstd pkgconf llvm@21 lld@21], list_of_names
    lock["list_of_homebrew_dependencies"].each do |entry|
      %w[arm64_tahoe arm64_golden_gate].each { |tag| assert_match(/\A\h{64}\z/, entry["bottle_sha256"][tag], "#{entry["formula"]} #{tag}") }
    end
  end
end

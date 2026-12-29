require_relative "spec_helper"
require_relative "../install_homebrew_dependencies"

# Keep the fixed revision and the live catalog independent.
class FakeHomebrew
  attr_accessor :bottle_platform, :bytes_by_url, :installed_by_name
  attr_reader :list_of_actions, :list_of_downloads, :poured_files, :source_by_name, :kegs

  def initialize
    @bottle_platform = "arm64_tahoe"
    @bytes_by_url = {}
    @installed_by_name = {}
    @list_of_actions = []
    @list_of_downloads = []
    @source_by_name = {}
    @kegs = {}
    @poured_files = {}
  end

  def formula_source(commit, name)
    @source_by_name.fetch([commit, name])
  end

  def contains_formula?(path, name, version)
    @kegs[File.binread(path)] == [name, version]
  end

  def list_of_installed_versions(name)
    @installed_by_name.fetch(name, [])
  end

  def install(path)
    bytes = File.binread(path)
    name, version = @kegs.fetch(bytes)
    @poured_files[File.basename(path)] = bytes
    @list_of_actions << [:install, name]
    @installed_by_name[name] = [version]
  end

  def uninstall(name)
    @list_of_actions << [:uninstall, name]
    @installed_by_name.delete(name)
  end

  def download_bottle(url, path)
    @list_of_downloads << url
    File.binwrite(path, @bytes_by_url.fetch(url))
  end
end

describe "install_homebrew_dependencies" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @work_dir = File.join(@dir, "work")
    FileUtils.mkdir_p(@work_dir)
    @homebrew = FakeHomebrew.new
    @commit = "a" * 40
    @list_of_pins = [pin("lz4", "1.11.1", "lz4 bytes"), pin("llvm@21", "21.1.8_1", "llvm bytes")]
    @lock = { "homebrew_core_commit" => @commit, "list_of_homebrew_dependencies" => @list_of_pins }
    @output = StringIO.new
  end

  after { FileUtils.rm_rf(@dir) }

  # The source hash binds the bottle digest to the same formula revision.
  def pin(name, pkg_version, bytes)
    sha256 = Digest::SHA256.hexdigest(bytes)
    repository = "homebrew/core/#{name.sub("@", "/")}"
    @homebrew.bytes_by_url["https://ghcr.io/v2/#{repository}/blobs/sha256:#{sha256}"] = bytes
    source = "  bottle do\n    sha256 cellar: :any, arm64_tahoe: \"#{sha256}\"\n  end\n"
    @homebrew.source_by_name[[@commit, name]] = source
    @homebrew.kegs[bytes] = [name, pkg_version]
    { "formula" => name, "pkg_version" => pkg_version, "ghcr_repository" => repository,
      "formula_sha256" => Digest::SHA256.hexdigest(source), "bottle_sha256" => { "arm64_tahoe" => sha256 } }
  end

  def install
    AmberGameKit::Tooling::InstallLockedHomebrewDependencies.new(lock: @lock, homebrew: @homebrew, work_dir: @work_dir, output: @output).perform
  end

  it "installs the verified files in lock order when the live catalog has moved" do
    @homebrew.source_by_name[["b" * 40, "lz4"]] = "  version \"1.12.0\"\n"
    install
    assert_equal [[:install, "lz4"], [:install, "llvm@21"]], @homebrew.list_of_actions
    assert_equal "llvm bytes", @homebrew.poured_files.fetch("llvm@21--21.1.8_1.arm64_tahoe.bottle.tar.gz")
    assert_match(/installed llvm@21 21\.1\.8_1 from the arm64_tahoe bottle/, @output.string)
  end

  it "removes a dependency at the locked or another version before installing its verified file" do
    @homebrew.installed_by_name = { "lz4" => ["1.11.1"], "llvm@21" => ["21.1.7"] }
    install
    assert_equal [[:uninstall, "lz4"], [:install, "lz4"], [:uninstall, "llvm@21"], [:install, "llvm@21"]], @homebrew.list_of_actions
    assert_equal({ "lz4" => ["1.11.1"], "llvm@21" => ["21.1.8_1"] }, @homebrew.installed_by_name)
  end

  # Homebrew 7.0.22 answers `brew reinstall /path/to/file.bottle.tar.gz` with
  # "Invalid tap name", and `brew install` of a file upgrades the locked
  # dependencies to the catalog's versions. The stand-in fails on both.
  it "gives brew the words that take a bottle file, for a new and an installed dependency" do
    log = File.join(@dir, "words")
    write_file(File.join(@dir, "bin/brew"), <<-SHELL)
#!/bin/sh
[ "$1 $2" = "list --versions" ] && { [ "$3" = lz4 ] && echo "lz4 1.11.1"; exit; }
echo "$*" >> "#{log}"
case "$*" in
  "reinstall "*) echo "Invalid tap name" >&2; exit 1 ;;
  "install /"*) echo "Would upgrade 1 dependency: lz4 1.11.1 -> 1.12.0" >&2; exit 1 ;;
esac
    SHELL
    File.chmod(0o755, File.join(@dir, "bin/brew"))
    machine = AmberGameKit::Tooling::HomebrewOnThisMachine.new
    fake = @homebrew
    %i[bottle_platform formula_source contains_formula? download_bottle].each do |question|
      machine.define_singleton_method(question) { |*list_of_words| fake.public_send(question, *list_of_words) }
    end
    path = ENV["PATH"]
    begin
      ENV["PATH"] = "#{File.join(@dir, "bin")}:#{path}"
      @homebrew = machine
      install
    ensure
      ENV["PATH"] = path
    end
    assert_equal ["uninstall --ignore-dependencies --force lz4",
                  "install --ignore-dependencies #{@work_dir}/lz4--1.11.1.arm64_tahoe.bottle.tar.gz",
                  "install --ignore-dependencies #{@work_dir}/llvm@21--21.1.8_1.arm64_tahoe.bottle.tar.gz"], File.readlines(log).map(&:chomp)
  end

  it "deletes a bottle whose sha256 differs from the lock and installs nothing" do
    url = @homebrew.bytes_by_url.keys.first
    @homebrew.bytes_by_url[url] = "tampered bytes"
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_match(/lz4 bottle sha256 is "#{Digest::SHA256.hexdigest("tampered bytes")}", lock says/, message)
    assert_empty Dir.children(@work_dir)
    assert_empty @homebrew.list_of_actions
  end

  it "refuses a download that left no file" do
    @homebrew.define_singleton_method(:download_bottle) { |_url, _path| }
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_equal "lz4 bottle sha256 is nil, lock says #{Digest::SHA256.hexdigest("lz4 bytes")}; deleted it", message
    assert_empty @homebrew.list_of_actions
  end

  it "removes several installed versions with one uninstall" do
    @homebrew.installed_by_name["lz4"] = ["1.10.0", "1.12.0"]
    install
    assert_equal [[:uninstall, "lz4"], [:install, "lz4"], [:install, "llvm@21"]], @homebrew.list_of_actions
  end

  it "refuses a last bottle with the wrong version before replacing the first keg" do
    @homebrew.installed_by_name["lz4"] = ["1.12.0"]
    @homebrew.kegs["llvm bytes"] = ["llvm@21", "21.1.9_1"]
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_equal "llvm@21 bottle lacks the 21.1.8_1 formula", message
    assert_equal({ "lz4" => ["1.12.0"] }, @homebrew.installed_by_name)
    assert_empty @homebrew.list_of_actions
  end

  it "pours the newest older macOS bottle on a Mac newer than the lock names" do
    @homebrew.bottle_platform = "arm64_golden_gate"
    install
    assert_equal "lz4 bytes", @homebrew.poured_files.fetch("lz4--1.11.1.arm64_tahoe.bottle.tar.gz")
  end

  it "installs only the dependency --only names" do
    AmberGameKit::Tooling::InstallLockedHomebrewDependencies.new(lock: @lock, homebrew: @homebrew, work_dir: @work_dir, output: @output,
                                                                 only_formula: "llvm@21").perform
    assert_equal [[:install, "llvm@21"]], @homebrew.list_of_actions
    assert_equal 1, @homebrew.list_of_downloads.size
  end

  it "refuses a Mac the lock has no bottle for" do
    @homebrew.bottle_platform = "x86_64_linux"
    message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_match(/no lz4 bottle for x86_64_linux/, message)
  end

  it "refuses a formula with no bottle block" do
    source = "class Lz4 < Formula\nend\n"
    @homebrew.source_by_name[[@commit, "lz4"]] = source
    @list_of_pins.first["formula_sha256"] = Digest::SHA256.hexdigest(source)
    refuse_before_download("toolchain.lock.json has no lz4 bottle for arm64_tahoe")
  end

  # Runs the block with a stand-in command first on PATH.
  def with_command(name, script)
    write_file(File.join(@dir, "bin", name), "#!/bin/sh\n#{script}\n")
    File.chmod(0o755, File.join(@dir, "bin", name))
    path = ENV["PATH"]
    ENV["PATH"] = "#{File.join(@dir, "bin")}:#{path}"
    yield AmberGameKit::Tooling::HomebrewOnThisMachine.new
  ensure
    ENV["PATH"] = path
  end

  it "reads a formula at the locked commit, and names the address of a download that failed" do
    url = "https://raw.githubusercontent.com/Homebrew/homebrew-core/#{@commit}/Formula/l/lz4.rb"
    with_command("curl", "for word; do :; done; printf %s \"$word\"") { |machine| assert_equal url, machine.formula_source(@commit, "lz4") }
    with_command("curl", "exit 22") do |machine|
      message = assert_raises(AmberGameKit::Tooling::Refusal) { machine.formula_source(@commit, "lz4") }.message
      assert_equal "download failed: #{url}", message
      message = assert_raises(AmberGameKit::Tooling::Refusal) { machine.download_bottle("https://ghcr.io/bottle", File.join(@dir, "bottle")) }.message
      assert_equal "download failed: https://ghcr.io/bottle", message
    end
  end

  it "lists no version, one or two, and names a brew command that failed with its output" do
    with_command("brew", "exit 1") { |machine| assert_empty machine.list_of_installed_versions("lz4") }
    with_command("brew", "echo 'lz4 1.11.1'") { |machine| assert_equal ["1.11.1"], machine.list_of_installed_versions("lz4") }
    with_command("brew", "echo 'lz4 1.11.1 1.12.0'") { |machine| assert_equal ["1.11.1", "1.12.0"], machine.list_of_installed_versions("lz4") }
    with_command("brew", "echo 'no room'; exit 1") do |machine|
      message = assert_raises(AmberGameKit::Tooling::Refusal) { machine.install("/bottles/lz4.tar.gz") }.message
      assert_equal "brew install --ignore-dependencies /bottles/lz4.tar.gz failed:\nno room\n", message
    end
  end

  def refuse_before_download(message)
    assert_equal message, assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
    assert_empty @homebrew.list_of_actions
    assert_empty @homebrew.list_of_downloads
  end

  it "requires the full lowercase core commit" do
    [nil, "a" * 39, "a" * 41, "x" * 40].each do |value|
      @lock["homebrew_core_commit"] = value
      refuse_before_download("invalid Homebrew core commit")
    end
  end

  it "refuses a missing or changed formula hash and any changed formula bytes" do
    last = @list_of_pins.last
    original = last.fetch("formula_sha256")
    [nil, "0" * 64, original[0, 63], original + "0"].each do |value|
      last["formula_sha256"] = value
      refuse_before_download("llvm@21 formula sha256 differs from the lock")
    end
    last["formula_sha256"] = original
    @homebrew.source_by_name.fetch([@commit, "llvm@21"]) << " "
    refuse_before_download("llvm@21 formula sha256 differs from the lock")
  end

  def use_all_six_pins
    @homebrew.bytes_by_url.clear
    @homebrew.kegs.clear
    @list_of_pins.replace(AmberGameKit::Tooling.toolchain_lock(kit_root).fetch("list_of_homebrew_dependencies").map do |item|
      pin(item.fetch("formula"), item.fetch("pkg_version"), item.fetch("formula"))
    end)
  end

  it "checks every locked bottle before downloading the first one" do
    use_all_six_pins
    @list_of_pins.each do |item|
      hashes = item.fetch("bottle_sha256")
      original = hashes.fetch("arm64_tahoe")
      [nil, "0" * 64, original[0, 63], original + "0"].each do |value|
        hashes["arm64_tahoe"] = value
        refuse_before_download("#{item.fetch("formula")} arm64_tahoe bottle sha256 differs from the pinned formula")
      end
      hashes["arm64_tahoe"] = original
    end
    install
    assert_equal %w[lz4 xz zstd pkgconf llvm@21 lld@21], @homebrew.list_of_actions.map(&:last)
  end

  it "leaves all installed versions intact when any download changes" do
    use_all_six_pins
    @homebrew.installed_by_name["lz4"] = ["1.12.0"]
    @homebrew.bytes_by_url.each_with_index do |(url, original), index|
      @homebrew.bytes_by_url[url] = "damaged"
      message = assert_raises(AmberGameKit::Tooling::Refusal) { install }.message
      assert_equal "#{original} bottle sha256 is \"#{Digest::SHA256.hexdigest("damaged")}\", lock says #{Digest::SHA256.hexdigest(original)}; deleted it", message
      assert_equal index + 1, @homebrew.list_of_downloads.length
      assert_equal({ "lz4" => ["1.12.0"] }, @homebrew.installed_by_name)
      assert_empty @homebrew.list_of_actions
      @homebrew.bytes_by_url[url] = original
      @homebrew.list_of_downloads.clear
    end
  end

  it "refuses an absent tag or whole bottle map even when a different tag could be poured" do
    @list_of_pins.last["bottle_sha256"] = { "arm64_sequoia" => "0" * 64 }
    refuse_before_download("llvm@21 arm64_tahoe bottle sha256 differs from the pinned formula")
    @list_of_pins.last.delete("bottle_sha256")
    refuse_before_download("llvm@21 arm64_tahoe bottle sha256 differs from the pinned formula")
  end

  it "reads the versioned embedded formula from the archive before the first pour" do
    brew = AmberGameKit::Tooling::HomebrewOnThisMachine.new
    entry = "lz4/1.11.1/.brew/lz4.rb"
    archive = File.join(@dir, "lz4--1.11.1.arm64_tahoe.bottle.tar.gz")
    write_file(File.join(@dir, entry), "class Lz4 < Formula\nend\n")
    assert system("/usr/bin/tar", "-czf", archive, "-C", @dir, entry)
    assert brew.contains_formula?(archive, "lz4", "1.11.1")
    refute brew.contains_formula?(archive, "lz4", "1.11.2")
    refute brew.contains_formula?(archive, "xz", "1.11.1")
    refute brew.contains_formula?(File.join(@dir, "missing"), "lz4", "1.11.1")
  end

  it "refuses a named dependency missing from the lock before downloading" do
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::InstallLockedHomebrewDependencies.new(lock: @lock, homebrew: @homebrew, work_dir: @work_dir, output: @output,
                                                                   only_formula: "lld@21").perform
    end.message
    assert_equal "toolchain.lock.json has no Homebrew dependency lld@21", message
    assert_empty @homebrew.list_of_downloads
    assert_empty @homebrew.list_of_actions
  end

  it "locks every Homebrew dependency of crystal-alpha and minecart with a tahoe and a golden_gate bottle" do
    lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    list_of_names = lock["list_of_homebrew_dependencies"].map { |entry| entry["formula"] }
    assert_equal %w[lz4 xz zstd pkgconf llvm@21 lld@21], list_of_names
    lock["list_of_homebrew_dependencies"].each do |entry|
      assert_match(/\A[a-f0-9]{64}\z/, entry["formula_sha256"])
      %w[arm64_tahoe arm64_golden_gate arm64_sequoia].each { |tag| assert_match(/\A\h{64}\z/, entry["bottle_sha256"][tag], "#{entry["formula"]} #{tag}") }
    end
  end
end

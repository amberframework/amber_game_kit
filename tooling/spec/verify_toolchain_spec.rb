require_relative "spec_helper"
require_relative "../verify_toolchain"

# A machine built in a temporary folder: fake Homebrew kegs whose commands
# print version lines, a fake brew JSON, and a PATH the spec controls.
class FakeToolchainMachine < AmberGameKit::Tooling::ToolchainOnThisMachine
  attr_accessor :env_path, :formula_by_name, :receipt_tap_by_keg, :ruby_description, :ruby_path, :tap_head_by_name,
                :opt_keg_by_name, :receipt_by_keg_path, :bottle_platform

  def initialize
    @formula_by_name = {}
    @receipt_tap_by_keg = {}
    @tap_head_by_name = {}
    @ruby_description = "ruby 2.6.10p210 (2022-04-12 revision 67958) [universal.arm64e-darwin25]"
    @ruby_path = "/usr/bin/ruby"
    @opt_keg_by_name = {}
    @receipt_by_keg_path = {}
    @bottle_platform = "arm64_tahoe"
  end

  def opt_keg(formula_name)
    @opt_keg_by_name[formula_name]
  end

  def brew_formula(name)
    @formula_by_name[name]
  end

  def tap_head(tap_name)
    @tap_head_by_name[tap_name]
  end

  def install_receipt(cellar_version_dir)
    return @receipt_by_keg_path[cellar_version_dir] if @receipt_by_keg_path.key?(cellar_version_dir)
    tap = @receipt_tap_by_keg[File.basename(File.dirname(cellar_version_dir))]
    tap ? { "source" => { "tap" => tap }, "poured_from_bottle" => true } : nil
  end
end

describe "verify_toolchain" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    @machine = FakeToolchainMachine.new
    crystal_bin = keg("agent-crystal", @lock["crystal_alpha"]["pkg_version"], "crystal-alpha", @lock["crystal_alpha"]["version_line"])
    minecart_bin = keg("minecart", @lock["minecart"]["pkg_version"], "minecart", @lock["minecart"]["version_line"])
    write_script(minecart_bin, "shards-alpha", "Shards 0.0")
    binaryen_bin = keg("binaryen", "126", "wasm-opt", "wasm-opt version 126")
    @link_bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(@link_bin)
    { "crystal-alpha" => crystal_bin, "minecart" => minecart_bin, "shards-alpha" => minecart_bin, "wasm-opt" => binaryen_bin }.each do |name, directory|
      File.symlink(File.join(directory, name), File.join(@link_bin, name))
    end
    @machine.env_path = @link_bin
    @machine.formula_by_name = {
      "crimson-knight/agent-crystal/agent-crystal" => formula("1.22.3-incremental-12", @lock["crystal_alpha"]["bottle_sha256"]["arm64_tahoe"]),
      "amberframework/amber_cli/minecart" => formula(@lock["minecart"]["version"], @lock["minecart"]["bottle_sha256"]["arm64_tahoe"]),
    }
    @machine.receipt_tap_by_keg = { "agent-crystal" => "crimson-knight/agent-crystal", "minecart" => "amberframework/amber_cli" }
    @lock["list_of_homebrew_dependencies"].each do |pin|
      keg_dir = File.join(@dir, "Cellar", pin["formula"], pin["pkg_version"])
      FileUtils.mkdir_p(keg_dir)
      @machine.opt_keg_by_name[pin["formula"]] = keg_dir
      @machine.receipt_by_keg_path[keg_dir] = { "poured_from_bottle" => true }
    end
    linker_pin = @lock["linux_sysroot"]["linker"]
    @linker_bin = File.join(@machine.opt_keg_by_name[linker_pin["formula"]], File.dirname(linker_pin["executable"]))
    write_script(@linker_bin, File.basename(linker_pin["executable"]), linker_pin["version_line"])
    @machine.tap_head_by_name = { "crimson-knight/agent-crystal" => @lock["crystal_alpha"]["tap_commit"], "amberframework/amber_cli" => @lock["minecart"]["tap_commit"] }
    @toolchain = File.join(@dir, "toolchain")
    %w[wasi-sdk wasm32-wasi-libs].each { |name| FileUtils.mkdir_p(File.join(@toolchain, name)) }
    write_script(File.join(@toolchain, "wasi-sdk", "bin"), "wasm-ld", "LLD 22.1.0")
    write_file(File.join(@toolchain, "binaryen", "README"), "binaryen tree")
    @chrome_executable = File.dirname(File.join(@toolchain, @lock["chrome_for_testing"]["executable"]))
    write_script(@chrome_executable, File.basename(@lock["chrome_for_testing"]["executable"]), "Google Chrome for Testing #{@lock["chrome_for_testing"]["version"]}")
    write_receipt
    @game = File.join(@dir, "game")
    # The game's relay pins the Amber the sample relay pins.
    pinned_amber_commit = AmberGameKit::Tooling.locked_amber_commit(File.join(kit_root, "sample_game", "relay", "shard.lock"))
    write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: https://github.com/amberframework/amber.git\n    version: 2.0.0-beta.18+git.commit.#{pinned_amber_commit}\n")
  end

  after { FileUtils.rm_rf(@dir) }

  # The receipt fetch_wasm_toolchain.rb writes: each locked archive sha256 and
  # each tree's sha256 as it stands now.
  def write_receipt
    list_of_entries = @lock["list_of_archives"] + [@lock["chrome_for_testing"].merge("name" => "chrome_for_testing")]
    write_json(File.join(@toolchain, "toolchain_receipt.json"),
               "sha256_by_name" => list_of_entries.map { |entry| [entry["name"], entry["sha256"]] }.to_h,
               "tree_sha256_by_name" => list_of_entries.map { |entry| [entry["name"], AmberGameKit::Tooling.tree_sha256(File.join(@toolchain, entry["install_as"]))] }.to_h)
  end

  def keg(formula_name, version, command_name, version_line)
    bin = File.join(@dir, "Cellar", formula_name, version, "bin")
    write_script(bin, command_name, version_line)
    bin
  end

  def formula(version, sha, tag = "arm64_tahoe")
    { "versions" => { "stable" => version }, "bottle" => { "stable" => { "files" => { tag => { "sha256" => sha } } } } }
  end

  def crystal_keg_dir
    File.realpath(File.join(@dir, "Cellar", "agent-crystal", @lock["crystal_alpha"]["pkg_version"]))
  end

  def verify(is_linux_relay_checked: false)
    AmberGameKit::Tooling::VerifyPinnedToolchain.new(lock: @lock, machine: @machine, toolchain_dir: @toolchain, game_root: @game,
                                                     is_linux_relay_checked: is_linux_relay_checked).perform
  end

  def refusal(is_linux_relay_checked: false)
    assert_raises(AmberGameKit::Tooling::Refusal) { verify(is_linux_relay_checked: is_linux_relay_checked) }.message
  end

  it "passes a machine that matches the lock" do
    result = verify
    assert_equal 6, result.list_of_passes.count { |line| line =~ /crystal-alpha|minecart|wasm-opt|wasm-ld|ruby|Amber/ }
    assert_includes result.list_of_passes, "llvm@21 21.1.8_1 (#{@machine.opt_keg_by_name["llvm@21"]})"
  end

  it "passes a macOS newer than the newest crystal-alpha bottle when Homebrew poured the older-tag bottle" do
    @machine.bottle_platform = "arm64_golden_gate"
    result = verify
    assert(result.list_of_notes.any? { |line| line.include?("arm64_golden_gate Mac runs the arm64_tahoe bottle") })
  end

  it "fails closed on a newer macOS when the older-tag bottle sha256 differs from the lock" do
    @machine.bottle_platform = "arm64_golden_gate"
    @machine.formula_by_name["crimson-knight/agent-crystal/agent-crystal"] = formula("1.22.3-incremental-12", "0" * 64)
    assert_match(/agent-crystal bottle sha256 for arm64_tahoe is "0{64}"/, refusal)
  end

  it "fails closed on a crystal-alpha keg at another revision" do
    other = keg("agent-crystal", "1.22.3-incremental-12_1", "crystal-alpha", @lock["crystal_alpha"]["version_line"])
    File.delete(File.join(@link_bin, "crystal-alpha"))
    File.symlink(File.join(other, "crystal-alpha"), File.join(@link_bin, "crystal-alpha"))
    assert_match(/not the crimson-knight\/agent-crystal\/agent-crystal 1.22.3-incremental-12 keg/, refusal)
  end

  it "fails closed on a Homebrew dependency at another version, missing, or built from source" do
    @machine.opt_keg_by_name["llvm@21"] = File.join(@dir, "Cellar", "llvm@21", "21.1.9")
    @machine.opt_keg_by_name.delete("pkgconf")
    zstd_keg = @machine.opt_keg_by_name["zstd"]
    @machine.receipt_by_keg_path[zstd_keg] = { "poured_from_bottle" => false }
    message = refusal
    assert_match(%r{llvm@21 is .*/21\.1\.9, lock says 21\.1\.8_1}, message)
    assert_match(/Homebrew dependency pkgconf is not installed/, message)
    assert_match(/zstd at .* was not poured from a bottle/, message)
  end

  # Homebrew writes its catalog's version into the receipt, so the installed
  # keg decides.
  it "judges a dependency by its installed keg when the receipt of crystal-alpha names a later catalog version" do
    @machine.receipt_by_keg_path[crystal_keg_dir] = { "source" => { "tap" => "crimson-knight/agent-crystal" }, "poured_from_bottle" => true,
                                                      "runtime_dependencies" => [{ "full_name" => "llvm@21", "pkg_version" => "21.1.9" }] }
    verify
    @machine.opt_keg_by_name["llvm@21"] = File.join(@dir, "Cellar", "llvm@21", "21.1.9")
    assert_match(%r{llvm@21 is .*/21\.1\.9, lock says 21\.1\.8_1}, refusal)
  end

  it "refuses a build PATH whose wasm-ld is not the WASI SDK's" do
    File.delete(File.join(@toolchain, "wasi-sdk", "bin", "wasm-ld"))
    write_script(File.join(@dir, "homebrew_bin"), "wasm-ld", "LLD 21.1.0")
    @machine.env_path = [@link_bin, File.join(@dir, "homebrew_bin")].join(File::PATH_SEPARATOR)
    assert_match(%r{the first wasm-ld on the build PATH is ".*homebrew_bin/wasm-ld", not the WASI SDK's}, refusal)
  end

  it "fails closed on a crystal-alpha bottle sha256 that differs from the lock" do
    @machine.formula_by_name["crimson-knight/agent-crystal/agent-crystal"] = formula("1.22.3-incremental-12", "0" * 64)
    assert_match(/agent-crystal bottle sha256 for arm64_tahoe is "0{64}", lock says dd6a6be0/, refusal)
  end

  it "fails closed on a tap checked out at another commit" do
    @machine.tap_head_by_name["crimson-knight/agent-crystal"] = "f" * 40
    assert_match(%r{the crimson-knight/agent-crystal tap is at "f{40}", lock says 0ee95ef4}, refusal)

  end

  def replace_minecart_keg(version, version_line)
    other = keg("minecart", version, "minecart", version_line)
    write_script(other, "shards-alpha", "Shards 0.0")
    %w[minecart shards-alpha].each do |name|
      File.delete(File.join(@link_bin, name))
      File.symlink(File.join(other, name), File.join(@link_bin, name))
    end
  end

  # The whole command for one pinned tool: the tap at the locked commit, then
  # the pinned bottle in place of every installed version.
  def tap_checkout(lock_name)
    pin = @lock[lock_name]
    tap = pin["formula"].split("/")[0, 2].join("/")
    repository = %("$(brew --repo #{tap})")
    "export HOMEBREW_NO_AUTO_UPDATE=1 && brew tap #{tap} && git -C #{repository} fetch --quiet origin #{pin["tap_commit"]} && " \
      "git -C #{repository} checkout --quiet --detach #{pin["tap_commit"]} && git -C #{repository} diff --quiet HEAD"
  end

  def keg_replacement(formula)
    " && brew trust --formula crimson-knight/agent-crystal/agent-crystal amberframework/amber_cli/minecart" \
      " && brew fetch #{formula} && brew uninstall --ignore-dependencies --force #{formula.split("/").last} && brew install --ignore-dependencies #{formula}\n"
  end

  it "names the pinned minecart and the command that installs it on a Mac one release behind or ahead" do
    version = @lock["minecart"]["version"]
    pinned_keg = @lock["minecart"]["pkg_version"]
    [version.sub(/\d+\z/) { |last| (last.to_i - 1).to_s }, version.sub(/\d+\z/) { |last| (last.to_i + 1).to_s }].each do |other|
      replace_minecart_keg(other, "Minecart #{other} (2026-12-31)")
      message = refusal
      assert_match(%r{minecart resolves to .*/Cellar/minecart/#{Regexp.escape(other)}/bin/minecart, not the amberframework/amber_cli/minecart #{Regexp.escape(pinned_keg)} keg}, message)
      assert_includes message, "this kit pins minecart #{pinned_keg}. To put this Mac on it, run: #{tap_checkout("minecart")}#{keg_replacement("amberframework/amber_cli/minecart")}"
      assert_includes message, "move to a kit commit whose toolchain.lock.json pins the new version"
      refute_includes message, "this kit pins crystal-alpha"
    end
  end

  it "names the pinned crystal-alpha and the command that replaces the agent-crystal keg" do
    other = keg("agent-crystal", "1.22.3-incremental-13", "crystal-alpha", "Crystal 1.22.3 (2026-12-31)")
    File.delete(File.join(@link_bin, "crystal-alpha"))
    File.symlink(File.join(other, "crystal-alpha"), File.join(@link_bin, "crystal-alpha"))
    message = refusal
    assert_includes message, "this kit pins crystal-alpha #{@lock["crystal_alpha"]["pkg_version"]}. To put this Mac on it, run: " \
                             "#{tap_checkout("crystal_alpha")}#{keg_replacement("crimson-knight/agent-crystal/agent-crystal")}"
    refute_includes message, "this kit pins minecart"
  end

  it "gives only the tap checkout when the pinned minecart is installed and its tap moved" do
    @machine.tap_head_by_name["amberframework/amber_cli"] = "f" * 40
    message = refusal
    assert_includes message, "To put this Mac on it, run: #{tap_checkout("minecart")}\n"
    refute_includes message, "brew uninstall"
  end

  it "gives the command when the tap moved to a formula with another version and bottle, as a Mac upgraded past the pin has" do
    @machine.tap_head_by_name["amberframework/amber_cli"] = "f" * 40
    @machine.formula_by_name["amberframework/amber_cli/minecart"] = formula("2025.11.25.99", "0" * 64)
    replace_minecart_keg("2025.11.25.99", "Minecart 2025.11.25.99 (2026-12-31)")
    assert_includes refusal, "run: #{tap_checkout("minecart")}#{keg_replacement("amberframework/amber_cli/minecart")}"
  end

  it "names the pin and the command when minecart is missing" do
    File.delete(File.join(@link_bin, "minecart"))
    message = refusal
    assert_match(/minecart is not on PATH/, message)
    assert_includes message, "run: #{tap_checkout("minecart")}#{keg_replacement("amberframework/amber_cli/minecart")}"
  end

  it "gives the command when minecart is missing and Homebrew does not load its formula, as before the tap is trusted" do
    File.delete(File.join(@link_bin, "minecart"))
    @machine.formula_by_name.delete("amberframework/amber_cli/minecart")
    message = refusal
    assert_includes message, "Homebrew has no formula amberframework/amber_cli/minecart"
    assert_includes message, "run: #{tap_checkout("minecart")}#{keg_replacement("amberframework/amber_cli/minecart")}"
  end

  # With the tap at the locked commit, a formula that differs from the lock
  # would install a bottle the lock does not name.
  it "gives no command when the tap at the locked commit holds another bottle sha256, whatever keg is installed" do
    @machine.formula_by_name["amberframework/amber_cli/minecart"] = formula(@lock["minecart"]["version"], "0" * 64)
    list_of_messages = [refusal]
    replace_minecart_keg("2025.11.25.99", "Minecart 2025.11.25.99 (2026-12-31)")
    list_of_messages << refusal
    File.delete(File.join(@link_bin, "minecart"))
    list_of_messages << refusal
    list_of_messages.each do |message|
      assert_match(/minecart bottle sha256 for arm64_tahoe is "0{64}"/, message)
      refute_includes message, "To put this Mac on it"
    end
  end

  it "fails closed on a crystal-alpha version line that differs" do
    write_script(File.join(crystal_keg_dir, "bin"), "crystal-alpha", "Crystal 1.22.2 (2026-10-01)")
    assert_match(/crystal-alpha --version printed "Crystal 1.22.2/, refusal)
  end

  it "fails closed on a crystal-alpha keg at another version" do
    other = keg("agent-crystal", "1.22.3-incremental-6", "crystal-alpha", @lock["crystal_alpha"]["version_line"])
    File.delete(File.join(@link_bin, "crystal-alpha"))
    File.symlink(File.join(other, "crystal-alpha"), File.join(@link_bin, "crystal-alpha"))
    assert_match(/not the crimson-knight\/agent-crystal\/agent-crystal 1.22.3-incremental-12 keg/, refusal)
  end

  it "refuses
 the crimson-knight/homebrew-tap shards-alpha" do
    refused_bin = keg("shards-alpha", "0.20.0", "shards-alpha", "Shards 0.20.0")
    File.delete(File.join(@link_bin, "shards-alpha"))
    File.symlink(File.join(refused_bin, "shards-alpha"), File.join(@link_bin, "shards-alpha"))
    assert_match(/refused crimson-knight\/tap\/shards-alpha formula/, refusal)
  end

  it "refuses minecart installed from another tap" do
    @machine.receipt_tap_by_keg["minecart"] = "crimson-knight/tap"
    assert_match(/minecart was installed from "crimson-knight\/tap"/, refusal)
  end

  it "refuses a wrong wasm-opt first on PATH" do
    wrong = File.join(@dir, "wrong_bin")
    write_script(wrong, "wasm-opt", "wasm-opt version 125")
    @machine.env_path = [wrong, @link_bin].join(File::PATH_SEPARATOR)
    assert_match(/printed "wasm-opt version 125", lock says \["wasm-opt version 126 \(version_126\)", "wasm-opt version 126"\]/, refusal)
  end

  it "refuses a PATH whose first wasm-opt is not the toolchain's binaryen" do
    write_script(File.join(@toolchain, "binaryen", "bin"), "wasm-opt", "wasm-opt version 126")
    write_receipt
    assert_equal File.join(@toolchain, "binaryen", "bin"), AmberGameKit::Tooling.build_path(@toolchain, @link_bin).split(":").first
    verify
    machine_path = @machine.env_path
    @machine.define_singleton_method(:resolve) { |name, _path| super(name, machine_path) }
    assert_match(/first wasm-opt on the build PATH is .*Cellar\/binaryen\/126\/bin\/wasm-opt, not the toolchain's/, refusal)
  end

  it "refuses a fetched tree whose receipt sha256 differs from the lock" do
    write_json(File.join(@toolchain, "toolchain_receipt.json"), "sha256_by_name" => { "wasi_sdk" => "f" * 64 })
    message = refusal
    assert_match(/wasi-sdk was fetched with sha256 "f{64}"/, message)
    assert_match(/wasm32-wasi-libs was fetched with sha256 nil/, message)
  end

  it "refuses a tree changed after it was unpacked, a missing binaryen tree and a receipt with no tree sha256" do
    write_file(File.join(@toolchain, "wasm32-wasi-libs", "libc.a"), "swapped")
    FileUtils.rm_rf(File.join(@toolchain, "binaryen"))
    message = refusal
    assert_match(%r{wasm32-wasi-libs hashes to \h{64}, the receipt recorded \h{64} at unpacking}, message)
    assert_match(/binaryen is missing: .*binaryen \(run fetch_wasm_toolchain.rb\)/, message)
    write_file(File.join(@toolchain, "binaryen", "README"), "binaryen tree")
    receipt = JSON.parse(File.read(File.join(@toolchain, "toolchain_receipt.json")))
    receipt.delete("tree_sha256_by_name")
    write_json(File.join(@toolchain, "toolchain_receipt.json"), receipt)
    assert_match(/the receipt has no tree sha256 for .*wasi-sdk/, refusal)
  end

  # kit#20 review 2 MINOR 2: a recorded chrome-headless-shell is rehashed too.
  it "refuses a chrome-headless-shell tree changed after it was unpacked, once the receipt records its fetch" do
    pin = @lock["chrome_headless_shell"]
    write_file(File.join(@toolchain, pin["executable"]), "shell")
    receipt = JSON.parse(File.read(File.join(@toolchain, "toolchain_receipt.json")))
    receipt["sha256_by_name"]["chrome_headless_shell"] = pin["sha256"]
    receipt["tree_sha256_by_name"]["chrome_headless_shell"] = AmberGameKit::Tooling.tree_sha256(File.join(@toolchain, pin["install_as"]))
    write_json(File.join(@toolchain, "toolchain_receipt.json"), receipt)
    verify
    write_file(File.join(@toolchain, pin["executable"]), "swapped")
    assert_match(%r{chrome-headless-shell hashes to \h{64}, the receipt recorded \h{64} at unpacking}, refusal)
    FileUtils.rm_rf(File.join(@toolchain, pin["install_as"]))
    assert_match(/chrome_headless_shell is missing: .* \(run fetch_wasm_toolchain.rb --chrome-headless-shell\)/, refusal)
  end

  it "refuses a missing Chrome for Testing and one at another version" do
    write_script(@chrome_executable, File.basename(@lock["chrome_for_testing"]["executable"]), "Google Chrome for Testing 157.0.1.1")
    write_receipt
    assert_match(/--version printed "Google Chrome for Testing 157\.0\.1\.1", lock says "Google Chrome for Testing 158\.0\.8127\.88"/, refusal)
    FileUtils.rm_rf(File.join(@toolchain, "chrome"))
    assert_match(/chrome_for_testing is missing: .* \(run fetch_wasm_toolchain.rb --chrome\)/, refusal)
  end

  it "refuses a Linux relay linker that prints another version when the Linux relay is checked" do
    write_script(@linker_bin, "ld.lld", "Homebrew LLD 23.1.2 (compatible with GNU linkers)")
    assert_match(%r{lld@21/21.1.8_1/bin/ld.lld --version printed "Homebrew LLD 23.1.2 .*", lock says "Homebrew LLD 21.1.8}, refusal(is_linux_relay_checked: true))
  end

  it "passes a wasm-only machine without lld@21, and refuses it when the Linux relay is checked" do
    @machine.opt_keg_by_name.delete("lld@21")
    result = verify
    refute(result.list_of_passes.any? { |line| line.include?("lld@21") || line.include?("Linux relay linker") })
    message = refusal(is_linux_relay_checked: true)
    assert_match(/Homebrew dependency lld@21 is not installed/, message)
    assert_match(/the Linux relay linker lld@21 is not installed/, message)
  end

  it "checks lld@21 and the Linux relay linker under --linux-relay" do
    result = verify(is_linux_relay_checked: true)
    assert_includes result.list_of_passes, "lld@21 21.1.8_1 (#{@machine.opt_keg_by_name["lld@21"]})"
    assert(result.list_of_passes.any? { |line| line.start_with?("Linux relay linker: Homebrew LLD 21.1.8") })
  end

  it "refuses a missing toolchain tree and a missing receipt" do

    FileUtils.rm_rf(File.join(@toolchain, "wasi-sdk"))
    File.delete(File.join(@toolchain, "toolchain_receipt.json"))
    message = refusal
    assert_match(/wasi_sdk is missing/, message)
    assert_match(/has no toolchain_receipt.json/, message)
  end

  it "refuses an unsupported Amber commit" do
    write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: x\n    version: 2.0.0-beta.16+git.commit.261cf2d3aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n")
    assert_match(/pins Amber "261cf2d3/, refusal)
  end

  it "tells the author of a game on an older Amber which commit to move to" do
    # v2.0.0-beta.19, which kit commits before 0.1.3 supported.
    write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: x\n    version: 2.0.0-beta.19+git.commit.c8c3b816c574ae718b7245c3c87d1e020b795daa\n")
    sample_relay_commit = AmberGameKit::Tooling.locked_amber_commit(File.join(kit_root, "sample_game", "relay", "shard.lock"))
    message = refusal
  assert_includes message, %(pins Amber "c8c3b816c574ae718b7245c3c87d1e020b795daa" (2.0.0-beta.19), older than this kit supports)
  assert_includes message, "set amber's commit in relay/shard.yml to #{sample_relay_commit}, run `minecart install` in relay/"
end

it "tells the author of a game on a newer Amber to keep it and wait for a newer kit release, never to move back" do
  write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: x\n    version: 2.0.0-beta.22+git.commit.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n")
  message = refusal
  assert_includes message, %(pins Amber "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" (2.0.0-beta.22), newer than this kit supports)
  assert_includes message, "a newer Amber needs a newer kit release: keep your Amber pin"
  refute_includes message, "set amber's commit"
end

it "gives both paths for an unlisted commit of the supported Amber version, which it cannot order" do
  write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: x\n    version: 2.0.0-beta.21+git.commit.cccccccccccccccccccccccccccccccccccccccc\n")
  message = refusal
  assert_includes message, "which this kit does not support"
  assert_includes message, "If your commit is older, set amber's commit in relay/shard.yml to"
  assert_includes message, "if it is newer, a newer Amber needs a newer kit release"
end

it "orders Amber versions, a release after its betas" do
  assert_equal(-1, AmberGameKit::Tooling.compare_amber_versions("2.0.0-beta.9", "2.0.0-beta.20"))
  assert_equal 1, AmberGameKit::Tooling.compare_amber_versions("2.0.0", "2.0.0-beta.20")
  assert_equal 0, AmberGameKit::Tooling.compare_amber_versions("2.0.0-beta.20", "2.0.0-beta.20")
  assert_nil AmberGameKit::Tooling.compare_amber_versions("main", "2.0.0-beta.20")
end

  it "refuses an Amber commit from before Amber::Server::BuildHTTPServer, which the kit's relay builds its server with" do
    write_file(File.join(@game, "relay", "shard.lock"), "version: 2.0\nshards:\n  amber:\n    git: x\n    version: 2.0.0-beta.18+git.commit.55818547a5865fad8af4d847f222e1b07d5433e7\n")
    assert_match(/pins Amber "55818547/, refusal)
  end

  it "refuses a Ruby other than /usr/bin/ruby" do
    @machine.ruby_path = "/opt/ruby/bin/ruby"
    assert_match(%r{Ruby is /opt/ruby/bin/ruby .*, not /usr/bin/ruby}, refusal)
  end

  it "refuses /usr/bin/ruby at a version the lock does not name" do
    @machine.ruby_description = "ruby 2.6.8p205 (2021-07-07 revision 67951) [universal.arm64e-darwin24]"
    assert_match(%r{/usr/bin/ruby is ruby 2.6.8p205 .*, lock says ruby 2.6.10}, refusal)
  end

  it "accepts the CI runner's /usr/bin/ruby at the locked version" do
    @machine.ruby_description = "ruby 2.6.10p210 (2022-04-12 revision 67958) [universal.arm64e-darwin25]"
    assert_includes verify.list_of_passes, @machine.ruby_description
  end
end

describe "verify_toolchain on this machine's Homebrew" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @path_before = ENV["PATH"]
    tap_repository = File.join(@dir, "tap")
    FileUtils.mkdir_p(tap_repository)
    system("git", "-C", tap_repository, "init", "-q") &&
      system("git", "-C", tap_repository, "-c", "user.email=spec@example.invalid", "-c", "user.name=spec", "commit", "-q", "--allow-empty", "-m", "tap")
    @tap_head = AmberGameKit::Tooling.git_head(tap_repository)
    # A brew that warns on stderr, as Homebrew does when a user who does not
    # own the prefix cannot write its API cache, and answers on stdout.
    write_file(File.join(@dir, "bin", "brew"), <<~SH)
      #!/bin/sh
      echo "Warning: cannot write the API cache lock (not the prefix owner)" >&2
      case "$1" in
        info) echo '{"formulae":[{"name":"minecart","linked_keg":"2025.11.25.10_5"}],"casks":[]}' ;;
        --repo) echo "#{tap_repository}" ;;
        --prefix) echo "#{@dir}" ;;
      esac
    SH
    File.chmod(0o755, File.join(@dir, "bin", "brew"))
    ENV["PATH"] = "#{File.join(@dir, "bin")}#{File::PATH_SEPARATOR}#{@path_before}"
  end

  after do
    ENV["PATH"] = @path_before
    FileUtils.rm_rf(@dir)
  end

  it "parses brew's stdout only, so a warning on stderr leaves the formula readable" do
    machine = AmberGameKit::Tooling::ToolchainOnThisMachine.new
    assert_equal "2025.11.25.10_5", machine.brew_formula("minecart")["linked_keg"]
  end

  it "reads the tap's commit past a warning on stderr" do
    assert_equal @tap_head, AmberGameKit::Tooling::ToolchainOnThisMachine.new.tap_head("amberframework/amber_cli")
  end
end

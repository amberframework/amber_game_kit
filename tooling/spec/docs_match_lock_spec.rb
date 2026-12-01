require_relative "spec_helper"

# The README and the guide are run as written by people starting a game, so
# every pin they name has to be the one toolchain.lock.json holds.
describe "the README and the guide" do
  include ToolingSpecHelper

  before do
    @lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    @readme = File.read(File.join(kit_root, "README.md"))
    @guide = File.read(File.join(kit_root, "docs", "guide.md"))
  end

  # Every 7-to-40-character hex word next to a tap name, in order.
  def list_of_named_commits(text, tap)
    text.scan(/#{Regexp.escape(tap)}`? at (?:tap commit )?`?(\h{7,40})/).flatten
  end

  it "name the tap commits the lock pins" do
    { "crimson-knight/agent-crystal" => @lock["crystal_alpha"]["tap_commit"],
      "amberframework/amber_cli" => @lock["minecart"]["tap_commit"] }.each do |tap, locked|
      [["README.md", @readme], ["docs/guide.md", @guide]].each do |name, text|
        named = list_of_named_commits(text, tap)
        refute_empty named, "#{name} names no commit for #{tap}"
        named.each { |commit| assert locked.start_with?(commit), "#{name} names #{tap} at #{commit}; the lock pins #{locked}" }
      end
    end
  end

  it "install every Homebrew pin verify_toolchain.rb checks, in the order CI does" do
    [@readme, @guide].each do |text|
      list_of_steps = ["install_homebrew_dependencies.rb", "pin_tap crimson-knight/agent-crystal", "pin_tap amberframework/amber_cli",
                       "brew install \"$(read_lock crystal_alpha formula)\"", "fetch_wasm_toolchain.rb --chrome"]
      positions = list_of_steps.map { |step| text.index(step) }
      assert positions.none?(&:nil?), "missing #{list_of_steps.zip(positions).select { |_step, at| at.nil? }.map(&:first).inspect}"
      assert_equal positions.sort, positions
    end
  end

  it "start new games from the release tag, verified against the commit its release notes publish" do
    version = File.read(File.join(kit_root, "shard.yml"))[/^version: (\S+)/, 1]
    tag = "v#{version}"
    assert_includes @guide, "git -C ../amber_game_kit checkout --quiet #{tag}\n"
    assert_includes @guide, 'kit_commit="$(git -C ../amber_game_kit rev-parse HEAD)"'
    assert_includes @guide, "https://api.github.com/repos/amberframework/amber_game_kit/releases/tags/#{tag}"
    assert_includes @guide, '[/^Commit: (\h{40})\s*$/, 1]'
    assert_includes @guide, '[ "$kit_commit" = "$release_commit" ]'
    assert_includes @guide, 'KIT_COMMIT="$kit_commit"'
    refute_match(/RELEASE_COMMIT|4483ed1/, @guide)
    refute_match(/^kit_commit=[^"]/, @guide)
  end

  it "fetch the wasm toolchain once, in step 2" do
    assert_equal 1, @guide.scan("fetch_wasm_toolchain.rb --chrome").size
  end
end

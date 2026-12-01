require_relative "spec_helper"
require_relative "../build_web"

describe "build_web" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @kit = File.join(@dir, "kit")
    @game = File.join(@dir, "game")
    write_file(File.join(@kit, "web", "kit", "input.js"), "export const input = 1;\n")
    write_file(File.join(@kit, "web", "kit", "probe", "performance_probe.js"), "export class PerformanceProbe {}\n")
    write_file(File.join(@game, "web", "kit", "old.js"), "stale\n")
  end

  after { FileUtils.rm_rf(@dir) }

  def copy(commit = "a" * 40)
    AmberGameKit::Tooling::CopyKitPagesIntoGame.new(game_root: @game, kit_root: @kit, kit_commit: commit).perform
  end

  it "copies the kit's web/kit, replacing the old copy" do
    copy
    assert File.exist?(File.join(@game, "web", "kit", "probe", "performance_probe.js"))
    refute File.exist?(File.join(@game, "web", "kit", "old.js"))
  end

  it "writes KIT_VERSION with the kit commit and the tree sha256 of the copy" do
    copy
    version = AmberGameKit::Tooling::KitVersion.read(File.join(@game, "web", "kit", "KIT_VERSION"))
    assert_equal "a" * 40, version.kit_commit
    expected = Digest::SHA256.hexdigest(
      "input.js\0#{Digest::SHA256.hexdigest("export const input = 1;\n")}\n" \
      "probe/performance_probe.js\0#{Digest::SHA256.hexdigest("export class PerformanceProbe {}\n")}\n"
    )
    assert_equal expected, version.tree_sha256
    assert_equal expected, AmberGameKit::Tooling.web_kit_tree_sha256(File.join(@game, "web", "kit")), "KIT_VERSION is left out of the hash"
  end

  it "changes the tree sha256 when one byte or one name changes" do
    first = copy.kit_version.tree_sha256
    write_file(File.join(@kit, "web", "kit", "input.js"), "export const input = 2;\n")
    second = copy.kit_version.tree_sha256
    refute_equal first, second
    FileUtils.mv(File.join(@kit, "web", "kit", "input.js"), File.join(@kit, "web", "kit", "inputs.js"))
    refute_equal second, copy.kit_version.tree_sha256
  end

  it "reads the kit commit from the game's shard.lock" do
    write_file(File.join(@game, "shard.lock"), "version: 2.0\nshards:\n  amber_game_kit:\n    git: https://github.com/amberframework/amber_game_kit.git\n    version: 0.1.0+git.commit.#{"b" * 40}\n")
    assert_equal "b" * 40, AmberGameKit::Tooling.kit_commit_for(@game, @kit)
  end

  it "reads the kit commit from the shard.lock beside lib/ when minecart installed the kit, not the app's HEAD" do
    app = File.join(@dir, "app")
    installed_kit = File.join(app, "lib", "amber_game_kit")
    game = File.join(app, "games", "quest")
    write_file(File.join(installed_kit, "tooling", "playtest.rb"), "# installed\n")
    write_file(File.join(game, "config", "tooling.json"), "{}\n")
    write_file(File.join(app, "shard.lock"), "version: 2.0\nshards:\n  amber_game_kit:\n    git: https://github.com/amberframework/amber_game_kit.git\n    version: 0.1.0+git.commit.#{"c" * 40}\n")
    system("git", "-C", app, "init", "-q") && system("git", "-C", app, "-c", "user.email=spec@example.invalid", "-c", "user.name=spec", "commit", "-q", "--allow-empty", "-m", "app")
    assert_equal "c" * 40, AmberGameKit::Tooling.kit_commit_for(game, installed_kit)
  end

  it "reads a kit checkout's own HEAD for the kit's sample game" do
    system("git", "-C", @kit, "init", "-q") && system("git", "-C", @kit, "-c", "user.email=spec@example.invalid", "-c", "user.name=spec", "commit", "-q", "--allow-empty", "-m", "kit")
    assert_equal AmberGameKit::Tooling.git_head(@kit), AmberGameKit::Tooling.kit_commit_for(@game, @kit)
  end

  it "refuses without a kit commit" do
    assert_raises(AmberGameKit::Tooling::Refusal) { copy("") }
  end
end

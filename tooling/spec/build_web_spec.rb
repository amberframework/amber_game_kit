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

  def commit_kit_checkout(kit)
    system("git", "-C", kit, "init", "-q") or raise "git init failed"
    system("git", "-C", kit, "add", "-A") && system("git", "-C", kit, "-c", "user.email=spec@example.invalid", "-c", "user.name=spec",
                                                    "commit", "-q", "--allow-empty", "-m", "kit") or raise "git commit failed"
    AmberGameKit::Tooling.git_head(kit)
  end

  def pin_game_to(game, commit)
    write_file(File.join(game, "shard.lock"), "version: 2.0\nshards:\n  amber_game_kit:\n    git: https://github.com/amberframework/amber_game_kit.git\n    version: 0.1.0+git.commit.#{commit}\n")
  end

  it "names a kit checkout's HEAD as the kit built, with the game's other pin beside it" do
    head = commit_kit_checkout(@kit)
    pin_game_to(@game, "b" * 40)
    assert_equal({ "kit_commit" => head, "kit_commit_pinned" => "b" * 40 }, AmberGameKit::Tooling.kit_commits_for_receipt(@game, @kit))
  end

  it "names the shard.lock pin beside lib/ as the kit built when minecart installed it, and no pin for a game that pins none" do
    app = File.join(@dir, "app")
    installed_kit = File.join(app, "lib", "amber_game_kit")
    game = File.join(app, "games", "quest")
    write_file(File.join(installed_kit, "tooling", "playtest.rb"), "# installed\n")
    pin_game_to(app, "c" * 40)
    assert_equal({ "kit_commit" => "c" * 40, "kit_commit_pinned" => nil }, AmberGameKit::Tooling.kit_commits_for_receipt(game, installed_kit))
    pin_game_to(game, "e" * 40)
    assert_equal({ "kit_commit" => "c" * 40, "kit_commit_pinned" => "e" * 40 }, AmberGameKit::Tooling.kit_commits_for_receipt(game, installed_kit))
  end

  it "reads back the pinned commit KIT_VERSION records, and nil from a KIT_VERSION written before it had one" do
    AmberGameKit::Tooling::CopyKitPagesIntoGame.new(game_root: @game, kit_root: @kit, kit_commit: "a" * 40, kit_commit_pinned: "b" * 40).perform
    version = AmberGameKit::Tooling::KitVersion.read(File.join(@game, "web", "kit", "KIT_VERSION"))
    assert_equal ["a" * 40, "b" * 40], [version.kit_commit, version.kit_commit_pinned]
    File.write(File.join(@game, "web", "kit", "KIT_VERSION"), "kit_commit=#{"a" * 40}\ntree_sha256=#{"0" * 64}\n")
    assert_nil AmberGameKit::Tooling::KitVersion.read(File.join(@game, "web", "kit", "KIT_VERSION")).kit_commit_pinned
  end

  # Issue #22 item 3: the command line used to write the game's pin as
  # kit_commit even when the tool's own kit was another commit.
  it "writes the kit the tool copied from as kit_commit when run from a kit checkout whose HEAD the game does not pin" do
    %w[build_web.rb kit_tooling.rb].each do |name|
      write_file(File.join(@kit, "tooling", name), File.read(File.join(kit_root, "tooling", name)))
    end
    head = commit_kit_checkout(@kit)
    pin_game_to(@game, "b" * 40)
    output, status = Open3.capture2e("/usr/bin/ruby", File.join(@kit, "tooling", "build_web.rb"), "--game-root", @game)
    assert status.success?, output
    version = AmberGameKit::Tooling::KitVersion.read(File.join(@game, "web", "kit", "KIT_VERSION"))
    assert_equal head, version.kit_commit
    assert_equal "b" * 40, version.kit_commit_pinned
    assert_includes output, "web/kit copied: kit #{head} (the game pins #{"b" * 40})"
  end
end

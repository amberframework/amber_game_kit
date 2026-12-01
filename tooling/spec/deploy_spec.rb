require_relative "spec_helper"
require_relative "../deploy"
require_relative "../rollback"

describe "deploy refusals" do
  include ToolingSpecHelper

  COMMIT = ("d" * 40).freeze
  KIT_COMMIT = ("e" * 40).freeze

  def lock_text(commit)
    "version: 2.0\nshards:\n  amber_game_kit:\n    git: https://github.com/amberframework/amber_game_kit.git\n    version: 0.1.0+git.commit.#{commit}\n"
  end

  def config
    { "game" => "sample", "wasm" => "web/wasm/sample.wasm", "binary" => "build/relay-linux-amd64", "srv_dir" => "/srv/sample",
      "unit" => "sample-relay.service", "service_user" => "sample", "plain_port" => 43150, "tls_port" => nil, "base_path" => "/sample/",
      "site_file" => "/etc/caddy/sites/agentc-consulting.caddy", "caddy_block" => "deploy/sample.caddy", "public_url" => "https://example.test/sample/" }
  end

  before do
    @dir = Dir.mktmpdir
    @kit = File.join(@dir, "kit")
    @game = File.join(@dir, "game")
    write_file(File.join(@kit, "web", "kit", "input.js"), "export const input = 1;\n")
    write_file(File.join(@game, "shard.lock"), lock_text(KIT_COMMIT))
    write_file(File.join(@game, "relay", "shard.lock"), lock_text(KIT_COMMIT))
    write_file(File.join(@game, "web", "wasm", "sample.wasm"), "\0asm")
    write_file(File.join(@game, "build", "relay-linux-amd64"), "ELF")
    write_json(File.join(@game, "build", "merge_gate", "#{COMMIT}.json"), "commit" => COMMIT, "passed" => true)
    AmberGameKit::Tooling::CopyKitPagesIntoGame.new(game_root: @game, kit_root: @kit, kit_commit: KIT_COMMIT).perform
  end

  after { FileUtils.rm_rf(@dir) }

  def refuse(is_dry_run: false)
    AmberGameKit::Tooling::RefuseUnsafeRelease.new(game_root: @game, config: config, kit_root: @kit, commit: COMMIT, is_dry_run: is_dry_run).perform
  end

  def refusal_message
    assert_raises(AmberGameKit::Tooling::Refusal) { refuse }.message
  end

  it "accepts a release with everything in place" do
    refuse
  end

  it "refuses a working tree with uncommitted changes to tracked files" do
    system("git", "-C", @game, "init", "-q") or raise "git init failed"
    system("git", "-C", @game, "-c", "user.email=spec@example.test", "-c", "user.name=spec", "add", "-A") or raise "git add failed"
    system("git", "-C", @game, "-c", "user.email=spec@example.test", "-c", "user.name=spec", "commit", "-qm", "release") or raise "git commit failed"
    refuse
    File.write(File.join(@game, "web", "wasm", "sample.wasm"), "\0asm edited")
    assert_match(/has uncommitted changes; commit first/, refusal_message)
    assert_match(/has uncommitted changes/, assert_raises(AmberGameKit::Tooling::Refusal) { refuse(is_dry_run: true) }.message)
  end

  it "refuses a missing wasm" do
    File.delete(File.join(@game, "web", "wasm", "sample.wasm"))
    assert_match(/missing or empty .*sample.wasm/, refusal_message)
  end

  it "refuses an empty wasm" do
    File.write(File.join(@game, "web", "wasm", "sample.wasm"), "")
    assert_match(/missing or empty/, refusal_message)
  end

  it "refuses a web/kit whose sha256 differs from KIT_VERSION" do
    File.write(File.join(@game, "web", "kit", "input.js"), "export const input = 'edited by hand';\n")
    message = refusal_message
    assert_match(/differs from KIT_VERSION/, message)
    assert_match(/differs from the locked kit/, message)
  end

  it "refuses a web/kit copied from another kit commit" do
    File.write(File.join(@game, "web", "kit", "KIT_VERSION"), "kit_commit=#{"f" * 40}\ntree_sha256=#{AmberGameKit::Tooling.web_kit_tree_sha256(File.join(@game, "web", "kit"))}\n")
    assert_match(/KIT_VERSION names kit f{40}, the game locks e{40}/, refusal_message)
  end

  it "refuses root and relay locks that pin different kit commits" do
    write_file(File.join(@game, "relay", "shard.lock"), lock_text("a" * 40))
    assert_match(/relay\/shard.lock pins "a{40}"/, refusal_message)
  end

  it "refuses a commit without a passing merge-gate receipt" do
    write_json(File.join(@game, "build", "merge_gate", "#{COMMIT}.json"), "commit" => COMMIT, "passed" => false)
    assert_match(/merge gate did not pass/, refusal_message)
    File.delete(File.join(@game, "build", "merge_gate", "#{COMMIT}.json"))
    assert_match(/no merge-gate receipt/, refusal_message)
  end

  # Review 3 (R3-n2): a receipt the merge gate wrote under
  # --allow-chrome-override deploys only when deploy is given the same flag.
  it "refuses a receipt passed with a Chrome override unless deploy is given --allow-chrome-override" do
    write_json(File.join(@game, "build", "merge_gate", "#{COMMIT}.json"), "commit" => COMMIT, "passed" => true,
                                                                       "chrome_override" => "/Applications/Other Chrome.app")
    assert_match(%r{measured with AMBER_GAME_KIT_CHROME=/Applications/Other Chrome.app.*--allow-chrome-override}, refusal_message)
    AmberGameKit::Tooling::RefuseUnsafeRelease.new(game_root: @game, config: config, kit_root: @kit, commit: COMMIT,
                                                   is_chrome_override_allowed: true).perform
    write_json(File.join(@game, "build", "merge_gate", "#{COMMIT}.json"), "commit" => COMMIT, "passed" => true, "chrome_override" => nil)
    refuse
  end

  it "refuses a missing relay binary except on a dry run" do
    File.delete(File.join(@game, "build", "relay-linux-amd64"))
    assert_match(/missing .*relay-linux-amd64/, refusal_message)
    refuse(is_dry_run: true)
  end

  it "writes the rollback target before switching, checks the release wasm, and manages a marked Caddy block" do
    script = AmberGameKit::Tooling.remote_deploy_script(config, "20261130-ddddddd", "0" * 64, [])
    assert script.index("ln -sfn \"$PREVIOUS\" /srv/sample/previous") < script.index("ln -sfn /srv/sample/releases/20261130-ddddddd /srv/sample/current")
    assert_includes script, "test -s /srv/sample/releases/20261130-ddddddd/public/sample/wasm/sample.wasm"
    assert_includes script, "# BEGIN amber-game-kit sample"
    assert_includes script, "caddy validate"
    refute_includes script, "ufw allow"
  end

  it "opens the TLS port only to the listed ranges when the game has a TLS listener" do
    tls_config = config.merge("tls_port" => 2053, "ufw_comment" => "cloudflare sample", "origin_key" => "/k", "origin_cert" => "/c",
                              "origin_ca_root" => "deploy/ca.pem", "origin_ca_root_sha256" => "1" * 64, "access_log" => "/var/log/sample/tls.log",
                              "fail2ban_jail" => "sample.local", "origin_name" => "example.test")
    script = AmberGameKit::Tooling.remote_deploy_script(tls_config, "r", "0" * 64, ["173.245.48.0/20"])
    assert_includes script, "ufw allow proto tcp from 173.245.48.0/20 to any port 2053"
    assert_includes script, "--tlsv1.3"
    assert_equal %w[release tls-off tls-on ufw-close], AmberGameKit::Tooling.rollback_scripts(tls_config).keys
    assert_equal %w[release], AmberGameKit::Tooling.rollback_scripts(config).keys
  end
end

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
    write_file(File.join(@game, "deploy", "sample.caddy"), "\t# BEGIN amber-game-kit sample\n\tredir /sample /sample/ 308\n\treverse_proxy /sample/* 127.0.0.1:43150\n\t# END amber-game-kit sample\n")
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

  # Review of PR #13 (m3): the block every later deploy is checked against is checked before packing.
  it "refuses a caddy_block file the route check would refuse once installed" do
    write_file(File.join(@game, "deploy", "sample.caddy"), "\tredir /sample /sample/ 308\n\treverse_proxy /sample/* 127.0.0.1:43150\n")
    assert_match(%r{sample.caddy: 2 /sample/ route line\(s\) without their marker block}, refusal_message)
    write_file(File.join(@game, "deploy", "sample.caddy"), "# nothing here\n")
    assert_match(/sample.caddy holds no amber-game-kit sample block with a route/, refusal_message)
    write_file(File.join(@game, "deploy", "sample.caddy"), "\t# BEGIN amber-game-kit sample\n\tredir /sample /sample/ 308\n\t# END amber-game-kit sample\n")
    assert_match(/sample.caddy: the marker block holds no \/sample\/ route with a reverse_proxy/, refusal_message)
    File.delete(File.join(@game, "deploy", "sample.caddy"))
    assert_match(/missing .*sample.caddy/, refusal_message)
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

# Kit issue #11 items 1-2 (GK3 review 73b4643 MAJOR 1, review 180b3ca NIT 5).
describe "deploy Caddy route check" do
  include ToolingSpecHelper

  # Answers the given site file for `cat`, as the host would.
  class StubSshRunner
    attr_reader :list_of_commands

    def initialize(site_text, is_read: true)
      @site_text = site_text
      @is_read = is_read
      @list_of_commands = []
    end

    def run(remote_command)
      @list_of_commands << remote_command
      [@site_text, @is_read]
    end
  end

  def config
    { "game" => "quest", "host" => "root@host.test", "base_path" => "/quest/", "site_file" => "/etc/caddy/sites/site.caddy",
      "caddy_block" => "deploy/quest.caddy" }
  end

  OTHER_GAME = "\t# BEGIN amber-game-kit woodshop\n\tredir /woodshop /woodshop/ 308\n\treverse_proxy /woodshop/* 127.0.0.1:43140\n\t# END amber-game-kit woodshop\n".freeze
  KIT_BLOCK = "\t# BEGIN amber-game-kit quest\n\t# Amberverse Quest\n\tredir /quest /quest/ 308\n\treverse_proxy /quest/* 127.0.0.1:43130 {\n" \
              "\t\theader_up X-Quest-Client-Address {client_ip}\n\t}\n\t# END amber-game-kit quest\n".freeze

  def site(body)
    "agentc.consulting {\n\troot * /srv/site\n#{OTHER_GAME}#{body}\treverse_proxy /questions/* 127.0.0.1:9000\n\tfile_server\n}\n"
  end

  def check(site_text, out: StringIO.new)
    AmberGameKit::Tooling::CheckCaddyRouteBlockOnHost.new(config: config, ssh_runner: StubSshRunner.new(site_text), out: out).perform
  end

  def refusal_for(site_text)
    assert_raises(AmberGameKit::Tooling::Refusal) { check(site_text) }.message
  end

  # Runs the host script's own check against site_text with the system awk; answers whether it passed.
  def host_check_passes?(site_text)
    Dir.mktmpdir do |dir|
      path = write_file(File.join(dir, "site.caddy"), site_text)
      script = AmberGameKit::Tooling.caddy_route_check_script(config.merge("site_file" => path))
      _output, status = Open3.capture2e("bash", "-c", "set -euo pipefail\n#{script}\necho checked")
      status.success?
    end
  end

  it "accepts the kit's own block, at preflight and in the host script" do
    out = StringIO.new
    assert_match(/PASS .*exactly one marker block/, check(site(KIT_BLOCK), out: out))
    assert_match(/PASS/, out.string)
    assert host_check_passes?(site(KIT_BLOCK))
  end

  it "refuses the bare live route (no markers) at preflight and in the host script" do
    bare = "\t# Amberverse Quest\n\tredir /quest /quest/ 308\n\treverse_proxy /quest/* 127.0.0.1:43130\n"
    message = refusal_for(site(bare))
    assert_match(/0 `# BEGIN amber-game-kit quest` and 0 `# END amber-game-kit quest`/, message)
    assert_match(%r{2 /quest/ route line\(s\) without their marker block}, message)
    assert_match(/wrap the live route in the markers by hand/, message)
    refute host_check_passes?(site(bare))
  end

  it "refuses two blocks" do
    message = refusal_for(site(KIT_BLOCK + KIT_BLOCK))
    assert_match(/it holds 2 `# BEGIN amber-game-kit quest` and 2/, message)
    refute host_check_passes?(site(KIT_BLOCK + KIT_BLOCK))
  end

  it "refuses a route outside the block, in every Caddy form that routes the path" do
    ["\treverse_proxy /quest/* 127.0.0.1:1\n", "\tredir /quest /quest/ 308\n", "\thandle_path /quest/* {\n\t}\n", "\thandle /quest/* {\n\t}\n",
     "\t@quest path /quest/*\n", "\t@quest {\n\t\tpath /quest/*\n\t}\n", "\troute /quest/* {\n\t}\n"].each do |outside|
      assert_match(/routes \/quest\/ outside the marker block/, refusal_for(site(KIT_BLOCK + outside)), outside)
      refute host_check_passes?(site(KIT_BLOCK + outside)), outside
    end
  end

  it "refuses a block with no reverse_proxy, and an end marker before the begin marker" do
    no_proxy = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(no_proxy)))
    refute host_check_passes?(site(no_proxy))
    reversed = "\t# END amber-game-kit quest\n\treverse_proxy /quest/* 127.0.0.1:1\n\t# BEGIN amber-game-kit quest\n"
    assert_match(/comes before/, refusal_for(site(reversed)))
    refute host_check_passes?(site(reversed))
  end

  it "accepts a block whose proxy sits inside a handle_path for the path (review of PR #13, m3)" do
    handled = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\thandle_path /quest/* {\n\t\treverse_proxy 127.0.0.1:43130\n\t}\n\t# END amber-game-kit quest\n"
    assert_match(/PASS/, check(site(handled)))
    assert host_check_passes?(site(handled))
  end

  it "refuses a block whose only proxy serves another path (review of PR #13, N4)" do
    other_proxy = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\treverse_proxy /other/* 127.0.0.1:1\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(other_proxy)))
    refute host_check_passes?(site(other_proxy))
    other_block = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\thandle /other/* {\n\t\treverse_proxy 127.0.0.1:1\n\t}\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(other_block)))
    refute host_check_passes?(site(other_block))
  end

  it "accepts a named path matcher used by the proxy or by a handle block, and ignores braces in comments (review of PR #13, P2, P3)" do
    one_line = "\t# BEGIN amber-game-kit quest\n\t@quest path /quest/*\n\treverse_proxy @quest 127.0.0.1:43130\n\t# END amber-game-kit quest\n"
    handled = "\t# BEGIN amber-game-kit quest\n\t@quest path /quest/*\n\thandle @quest {\n\t\treverse_proxy 127.0.0.1:43130\n\t}\n\t# END amber-game-kit quest\n"
    block_matcher = "\t# BEGIN amber-game-kit quest\n\t@quest {\n\t\tpath /quest/*\n\t}\n\treverse_proxy @quest 127.0.0.1:43130\n\t# END amber-game-kit quest\n"
    [one_line, handled, block_matcher].each do |body|
      assert_match(/PASS/, check(site(body)), body)
      assert host_check_passes?(site(body)), body
    end
    other_matcher = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\t@other path /other/*\n\treverse_proxy @other 127.0.0.1:1\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(other_matcher)))
    refute host_check_passes?(site(other_matcher))
    comment_brace = "\t# BEGIN amber-game-kit quest\n\thandle /quest/* {\n\t\t# keep this block short {\n\t\trespond 204\n\t}\n\treverse_proxy /other/* 127.0.0.1:1\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(comment_brace)))
    refute host_check_passes?(site(comment_brace))
  end

  it "refuses a line outside the block that uses the block's matcher for the path (review of PR #13, Q2)" do
    matcher_block = "\t# BEGIN amber-game-kit quest\n\t@quest path /quest/*\n\thandle @quest {\n\t\treverse_proxy 127.0.0.1:1\n\t}\n\t# END amber-game-kit quest\n"
    ["\thandle @quest {\n\t\trespond 404\n\t}\n", "\theader @quest X-Game quest\n", "\treverse_proxy @quest 127.0.0.1:2\n"].each do |outside|
      assert_match(/line \d+ routes \/quest\/ outside the marker block: [a-z_]+ @quest/, refusal_for(site(matcher_block + outside)), outside)
      refute host_check_passes?(site(matcher_block + outside)), outside
    end
    # Before the block too, and with tabs as separators.
    assert_match(/routes \/quest\/ outside the marker block: header\t@quest/, refusal_for(site("\theader\t@quest X-Game quest\n" + matcher_block)))
    refute host_check_passes?(site("\theader\t@quest X-Game quest\n" + matcher_block))
    # Another matcher's name outside the block, a comment naming @quest, and a longer name stay allowed.
    ["\theader @other X-Game other\n", "\t# handle @quest is inside the block\n", "\theader @quest2 X-Game other\n"].each do |allowed|
      assert_match(/PASS/, check(site(matcher_block + allowed)), allowed)
      assert host_check_passes?(site(matcher_block + allowed)), allowed
    end
  end

  it "counts a path matcher's `path` only at the matcher block's own depth, so `not { path }` is not the game's matcher (review of PR #13, Q4)" do
    not_block = "\t# BEGIN amber-game-kit quest\n\tredir /quest /quest/ 308\n\t@notquest {\n\t\tnot {\n\t\t\tpath /quest/*\n\t\t}\n\t}\n" \
                "\treverse_proxy @notquest 127.0.0.1:1\n\t# END amber-game-kit quest\n"
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(not_block)))
    refute host_check_passes?(site(not_block))
    # The matcher's own `path` after the nested block still counts.
    after_nested = "\t# BEGIN amber-game-kit quest\n\t@quest {\n\t\tnot {\n\t\t\theader X-Skip 1\n\t\t}\n\t\tpath /quest/*\n\t}\n" \
                   "\treverse_proxy @quest 127.0.0.1:43130\n\t# END amber-game-kit quest\n"
    assert_match(/PASS/, check(site(after_nested)))
    assert host_check_passes?(site(after_nested))
  end

  it "writes the host script's awk escapes as text, with no raw carriage return or tab byte in its program (review of PR #13, Q5)" do
    script = AmberGameKit::Tooling.caddy_route_check_script(config.merge("site_file" => "/srv/caddy/site.caddy"))
    program = script[/'\n(.*)'/m, 1]
    refute_nil program
    refute_includes program, "\r"
    refute_includes program, "\t"
    assert_includes program, 'sub(/\r$/, "", line)'
  end

  it "agrees with the host script on an end marker before the begin marker and on CRLF line endings (review of PR #13, m4)" do
    early_end = "\t# END amber-game-kit quest\n\t# BEGIN amber-game-kit quest\n\treverse_proxy /quest/* 127.0.0.1:1\n"
    assert_match(/comes before|exactly one/, refusal_for(site(early_end)))
    refute host_check_passes?(site(early_end))
    crlf = site(KIT_BLOCK).gsub("\n", "\r\n")
    assert_match(/PASS/, check(crlf))
    assert host_check_passes?(crlf)
  end

  it "accepts a site with no route of the game yet (first deploy adds the block), and leaves other paths alone" do
    out = StringIO.new
    assert_match(/NOTE .*no quest route yet/, check(site(""), out: out))
    assert host_check_passes?(site(""))
    refute_match(/quest/, OTHER_GAME)
  end

  # Pocket Rally's live block: players use /rally/, the relay serves /pocket_rally/.
  MAPPED_BLOCK = "\t# BEGIN amber-game-kit quest\n\t# Quest page and relay. The relay serves /quest/; the public path is /play/.\n" \
                 "\tredir /play /play/ 308\n\thandle_path /play/* {\n\t\trewrite * /quest{path}\n\t\treverse_proxy 127.0.0.1:43130 {\n" \
                 "\t\t\theader_up X-Quest-Client-Address {client_ip}\n\t\t}\n\t}\n\t# END amber-game-kit quest\n".freeze

  def mapped_config
    config.merge("public_url" => "https://agentc.consulting/play/")
  end

  def mapped_check(site_text)
    AmberGameKit::Tooling::CheckCaddyRouteBlockOnHost.new(config: mapped_config, ssh_runner: StubSshRunner.new(site_text), out: StringIO.new).perform
  end

  def mapped_refusal_for(site_text)
    assert_raises(AmberGameKit::Tooling::Refusal) { mapped_check(site_text) }.message
  end

  def mapped_host_check_passes?(site_text)
    Dir.mktmpdir do |dir|
      site_path = write_file(File.join(dir, "site.caddy"), site_text)
      script = AmberGameKit::Tooling.caddy_route_check_script(mapped_config.merge("site_file" => site_path))
      _output, status = Open3.capture2e("bash", "-c", "set -euo pipefail\n#{script}\necho checked")
      status.success?
    end
  end

  it "accepts a block that maps the public path onto the base path, at preflight and in the host script" do
    assert_match(/PASS .*exactly one marker block/, mapped_check(site(MAPPED_BLOCK)))
    assert mapped_host_check_passes?(site(MAPPED_BLOCK))
    assert mapped_host_check_passes?(site(MAPPED_BLOCK).gsub("\n", "\r\n"))
    # Without a public_url that names /play/, /play/ is not the game's path, and the block proxies no /quest/ route.
    assert_match(/holds no \/quest\/ route with a reverse_proxy/, refusal_for(site(MAPPED_BLOCK)))
    refute host_check_passes?(site(MAPPED_BLOCK))
  end

  it "refuses a public-path block that does not rewrite onto the base path or holds no proxy" do
    no_rewrite = MAPPED_BLOCK.sub("\t\trewrite * /quest{path}\n", "")
    other_rewrite = MAPPED_BLOCK.sub("rewrite * /quest{path}", "rewrite * /other{path}")
    no_proxy = "\t# BEGIN amber-game-kit quest\n\tredir /play /play/ 308\n\thandle_path /play/* {\n\t\trewrite * /quest{path}\n\t\trespond 204\n\t}\n\t# END amber-game-kit quest\n"
    proxy_after = "\t# BEGIN amber-game-kit quest\n\thandle_path /play/* {\n\t\trewrite * /quest{path}\n\t}\n\treverse_proxy /other/* 127.0.0.1:1\n\t# END amber-game-kit quest\n"
    [no_rewrite, other_rewrite, no_proxy, proxy_after].each do |body|
      assert_match(/holds no \/quest\/ route with a reverse_proxy/, mapped_refusal_for(site(body)), body)
      refute mapped_host_check_passes?(site(body)), body
    end
  end

  it "refuses a public-path route outside the block" do
    outside = "\tredir /play /play/ 308\n"
    assert_match(%r{routes /quest/ outside the marker block: redir /play}, mapped_refusal_for(site(MAPPED_BLOCK + outside)))
    refute mapped_host_check_passes?(site(MAPPED_BLOCK + outside))
  end

  it "takes the public path from public_url, and none when it is the base path" do
    assert_equal "/play/", AmberGameKit::Tooling.public_path_mapped_onto_base_path(mapped_config)
    assert_equal "/play/", AmberGameKit::Tooling.public_path_mapped_onto_base_path(config.merge("public_url" => "https://agentc.consulting/play"))
    assert_nil AmberGameKit::Tooling.public_path_mapped_onto_base_path(config.merge("public_url" => "https://agentc.consulting/quest/"))
    assert_nil AmberGameKit::Tooling.public_path_mapped_onto_base_path(config)
    assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling.public_path_mapped_onto_base_path(config.merge("public_url" => "https://agentc.consulting/games/play/"))
    end
  end

  it "refuses when the site file cannot be read, and a base path the check cannot carry" do
    runner = StubSshRunner.new("cat: /etc/caddy/sites/site.caddy: No such file or directory", is_read: false)
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::CheckCaddyRouteBlockOnHost.new(config: config, ssh_runner: runner, out: StringIO.new).perform
    end.message
    assert_match(/could not read .*site.caddy on root@host.test/, message)
    assert_equal ["cat /etc/caddy/sites/site.caddy"], runner.list_of_commands
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling.caddy_route_line_pattern("/quest(.*)/") }
  end

  it "runs the host script's route check before the switch" do
    deploy_config = config.merge("wasm" => "web/wasm/quest.wasm", "srv_dir" => "/srv/quest", "unit" => "quest-relay.service",
                                 "service_user" => "quest", "plain_port" => 43130, "tls_port" => nil)
    script = AmberGameKit::Tooling.remote_deploy_script(deploy_config, "r1", "0" * 64, [])
    check_at = script.index("awk -v begin_marker=")
    assert check_at, "the host script checks the route"
    assert check_at < script.index("ln -sfn /srv/quest/releases/r1 /srv/quest/current")
    assert check_at < script.index("PREVIOUS=$(readlink")
  end
end

describe "deploy live-wasm check over TLS 1.3" do
  include ToolingSpecHelper

  WASM = "\0asm live release bytes".b.freeze

  # A local HTTPS server with a throwaway certificate for 127.0.0.1, speaking
  # only the TLS versions given; answers [url, ca_file, server].
  def start_https_server(dir, min_version:, max_version:)
    key = OpenSSL::PKey::RSA.new(2048)
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    certificate.public_key = key.public_key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new(certificate, certificate)
    certificate.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
    certificate.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
    certificate.sign(key, OpenSSL::Digest::SHA256.new)
    ca_file = write_file(File.join(dir, "ca.pem"), certificate.to_pem)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key
    context.min_version = min_version
    context.max_version = max_version
    tcp = TCPServer.new("127.0.0.1", 0)
    server = OpenSSL::SSL::SSLServer.new(tcp, context)
    Thread.new do
      loop do
        begin
          connection = server.accept
        rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
          break if tcp.closed?
          next
        end
        begin
          nil until connection.gets.to_s.strip.empty?
          connection.write("HTTP/1.1 200 OK\r\nContent-Type: application/wasm\r\nContent-Length: #{WASM.bytesize}\r\nConnection: close\r\n\r\n")
          connection.write(WASM)
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
          nil
        ensure
          connection.close rescue nil
        end
      end
    end
    ["https://127.0.0.1:#{tcp.addr[1]}/quest/wasm/quest.wasm", ca_file, tcp]
  end

  TLS1_3 = AmberGameKit::Tooling::VerifyLiveWasmMatchesRelease::TLS1_3_VERSION_NUMBER

  def verify(url, ca_file, expected_sha256)
    AmberGameKit::Tooling::VerifyLiveWasmMatchesRelease.new(url: url, expected_sha256: expected_sha256, ca_file: ca_file).perform
  end

  it "succeeds against a local TLS 1.3 server serving the release's wasm, and refuses a mismatch" do
    Dir.mktmpdir do |dir|
      url, ca_file, tcp = start_https_server(dir, min_version: TLS1_3, max_version: TLS1_3)
      begin
        assert_equal Digest::SHA256.hexdigest(WASM), verify(url, ca_file, Digest::SHA256.hexdigest(WASM))
        message = assert_raises(AmberGameKit::Tooling::Refusal) { verify(url, ca_file, "0" * 64) }.message
        assert_match(/has sha256 #{Digest::SHA256.hexdigest(WASM)}, the release has 0{64}/, message)
      ensure
        tcp.close
      end
    end
  end

  it "refuses a server that offers no TLS 1.3, and a plain http URL" do
    Dir.mktmpdir do |dir|
      url, ca_file, tcp = start_https_server(dir, min_version: OpenSSL::SSL::TLS1_2_VERSION, max_version: OpenSSL::SSL::TLS1_2_VERSION)
      begin
        message = assert_raises(AmberGameKit::Tooling::Refusal) { verify(url, ca_file, Digest::SHA256.hexdigest(WASM)) }.message
        assert_match(/could not fetch .* over TLS 1.3/, message)
      ensure
        tcp.close
      end
    end
    assert_match(/not an https URL/, assert_raises(AmberGameKit::Tooling::Refusal) { verify("http://127.0.0.1:1/x.wasm", nil, "0" * 64) }.message)
  end
end

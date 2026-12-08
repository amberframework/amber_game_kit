require_relative "spec_helper"
require_relative "../allow_page_origin_on_relay"
require_relative "../deploy"

describe AmberGameKit::Tooling::AllowPageOriginOnRelay do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @game = File.join(@dir, "game")
    @stage = File.join(@dir, "stage")
    FileUtils.mkdir_p(@stage)
    @source_file = write_file(File.join(@game, "relay", "config", "environments", "production.yml"), "name: sample\nserver:\n  port: 4232\n")
    @staged_file = File.join(@stage, "config", "environments", "production.yml")
  end
  after { FileUtils.rm_rf(@dir) }

  def stage_relay_config(tls_port: 8443, public_url: "https://games.example.com/sample_game/")
    AmberGameKit::Tooling.stage_relay_config(@game, @stage, "tls_port" => tls_port, "public_url" => public_url)
  end

  def allow(page_url)
    AmberGameKit::Tooling::AllowPageOriginOnRelay.new(environment_file: @source_file, page_url: page_url)
  end

  # spec/relay/page_origin_spec.cr opens real handshakes with this fixture.
  it "lists exactly public_url's origin in the release's production.yml when the game has a TLS port, and leaves the game's own file alone" do
    before_deploy = File.read(@source_file)
    stage_relay_config
    fixture = File.read(File.join(kit_root, "spec", "fixtures", "relay", "websockets_section.yml"))
    assert_equal "#{before_deploy}\n#{fixture}", File.read(@staged_file)
    assert_equal before_deploy, File.read(@source_file)
  end

  it "adds nothing for a game with no TLS port, whose page and socket share an origin" do
    stage_relay_config(tls_port: nil)
    assert_equal File.read(@source_file), File.read(@staged_file)
  end

  it "adds a section the sample game's production.yml still parses with" do
    FileUtils.cp(File.join(kit_root, "sample_game", "relay", "config", "environments", "production.yml"), @source_file)
    shipped = YAML.safe_load(File.read(@source_file))
    stage_relay_config
    assert_equal shipped.merge("websockets" => { "allowed_origins" => ["https://games.example.com"] }), YAML.safe_load(File.read(@staged_file))
  end

  it "keeps a game's own websockets section that lists the page or every origin, and refuses one that leaves the page out" do
    ['["https://games.example.com", "https://www.example.com"]', '["*"]'].each do |allowed_origins|
      File.write(@source_file, "name: sample\nwebsockets:\n  allowed_origins: #{allowed_origins}\n")
      FileUtils.rm_rf(File.join(@stage, "config"))
      stage_relay_config
      assert_equal File.read(@source_file), File.read(@staged_file)
    end
    ["\n  allowed_origins: [\"https://www.example.com\"]", "\n  heartbeat_interval_seconds: 20", ""].each do |section|
      File.write(@source_file, "name: sample\nwebsockets:#{section}\n")
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { allow("https://games.example.com/sample_game/").perform }
      assert_includes refusal.message, 'add "https://games.example.com" to it'
    end
  end

  it "writes an origin as a browser sends it, and refuses an address that has none" do
    assert_equal "https://games.example.com", allow("https://Games.Example.com:443/sample_game/").page_origin
    assert_equal "http://127.0.0.1:4232", allow("http://127.0.0.1:4232/sample_game/").page_origin
    [nil, "", "games.example.com/sample_game/", "ftp://games.example.com/", "https:///sample_game/", "https://bad host/", " https://games.example.com/",
     "https://gämes.example.com/", "https://games.example.com:port/", "https://games.example.com./"].each do |url|
      assert_raises(AmberGameKit::Tooling::Refusal) { allow(url).page_origin }
    end
  end

  it "refuses a file the section cannot be added to as text, and leaves it as it was" do
    ["name: sample\n...\n", "{ name: sample }\n", "  name: sample\n  server:\n    port: 4232\n"].each do |text|
      File.write(@source_file, text)
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { allow("https://games.example.com/sample_game/").perform }
      assert_includes refusal.message, 'allowed_origins with "https://games.example.com"'
      assert_equal text, File.read(@source_file)
    end
  end

  it "refuses a production.yml the relay could not read" do
    ["name: [sample\n", "- name\n", "sample\n", "name: sample\nwebsockets: [\"https://games.example.com\"]\n"].each do |text|
      File.write(@source_file, text)
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { allow("https://games.example.com/sample_game/").perform }
      assert_includes refusal.message, "production.yml"
      assert_equal text, File.read(@source_file)
    end
  end

  it "refuses an unreadable public_url in the Caddy route check, which a deploy runs first" do
    assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling.public_path_mapped_onto_base_path("base_path" => "/sample_game/", "public_url" => "https://bad host/sample_game/")
    end
  end

  it "refuses a bad public_url at preflight, before the host is asked anything" do
    write_file(File.join(@game, "config", "deploy.json"),
               JSON.generate("ssh_key" => "/dev/null", "host" => "nobody@host.invalid", "tls_port" => 8443, "public_url" => "https://games.example.com./"))
    output, status = Open3.capture2e("/usr/bin/ruby", File.join(kit_root, "tooling", "deploy.rb"), "--game-root", @game, "--preflight")
    refute status.success?
    assert_includes output, "ends in a dot"
    refute_includes output, "host.invalid"
  end
end

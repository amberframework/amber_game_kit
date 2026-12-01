require "./spec_helper"

include AmberGameKit::Relay

describe AmberGameKit::Relay do
  describe ".register_settings" do
    it "registers every kit section with its defaults" do
      Amber.settings.custom(:game_limits, GameLimits).room_grace_period_minutes.should eq(15)
      Amber.settings.custom(:game_limits, GameLimits).reopen_token_lifetime_hours.should eq(12)
      Amber.settings.custom(:game_limits, GameLimits).max_wrong_join_codes_per_network_per_hour.should eq(20)
      Amber.settings.custom(:tls_listener, TlsListenerSettings).enabled?.should be_false
      Amber.settings.custom(:webrtc, WebrtcSettings).enabled?.should be_true
      Amber.settings.custom(:game_cost, GameCost).screens_per_measured_game.should eq(5)
      Amber.settings.custom(:client_address, ClientAddressRules).ipv6_prefix_length.should eq(64)
    end
  end

  describe ".registry" do
    it "raises until a registry is installed" do
      expect_raises(RegistryNotInstalled) { AmberGameKit::Relay.registry }
      registry = spec_registry
      AmberGameKit::Relay.install(registry).should be(registry)
      AmberGameKit::Relay.registry.should be(registry)
    end
  end

  it "types the boot path a game's relay runs" do
    typeof(Registry.from_amber_settings).should eq(Registry)
    typeof(AmberGameKit::Relay.serve).should eq(Nil)
    typeof(GameSocket.new(memory_socket[0], HTTP::Server::Context.new(HTTP::Request.new("GET", "/"), HTTP::Server::Response.new(IO::Memory.new)))).should eq(GameSocket)
  end
end

describe Registry do
  describe ".from_amber_settings" do
    it "refuses to boot with an empty secret_key_base, then builds the game's registry when the WebSocket limit carries a party_copy" do
      settings = Amber.settings
      previous_secret = settings.secret_key_base
      settings.secret_key_base = ""
      expect_raises(SettingsRefused, /secret_key_base/) { Registry.from_amber_settings }
      settings.secret_key_base = SPEC_SECRET_KEY_BASE
      Registry.from_amber_settings.message_kind_set.party_copy_max_bytes.should eq(MessageKindSet.party_copy_max_bytes(24_576))
    ensure
      settings.secret_key_base = previous_secret if settings && previous_secret
    end
  end
end

describe HealthSummary do
  it "reports rooms, games, paths and budget in one line" do
    registry = spec_registry
    open_room_with_guests(registry, 1)
    text = HealthSummary.new(registry, "sample").text
    text.should start_with("sample relay ok, 1 rooms open, 1 games active of 60 allowed")
    text.should contain("through the relay only 1")
  end
end

describe GameCost do
  it "refuses figures that do not line up" do
    expect_raises(GameCost::FiguresInvalid) do
      GameCost.new(list_of_relay_only_shares: [0.5, 0.1], list_of_games_on_tls_listener: [1.0, 1.0], list_of_games_through_proxy: [1.0, 1.0]).check_figures!
    end
  end

  it "prices a measured-shape game on the TLS listener at 1 / games carried" do
    GameCost.new.cost_of_new_game(ListenerRoute::TlsListener).should be_close(1.0 / 22, 1e-9)
  end
end

describe OpenTimeHistogram do
  it "records believable link times and reports p50 and p95" do
    histogram = OpenTimeHistogram.new
    histogram.record(ConnectionPath::Direct, 90).should be_true
    histogram.record(ConnectionPath::Direct, 70_000).should be_false
    histogram.text.should contain("direct links opened 1 (p50 <=100 ms, p95 <=100 ms)")
  end
end

require "../spec_helper"

describe AmberGameKit::Mac::ListRelayRoutes do
  it "gives only the page route when the game runs no TLS listener" do
    list_of_routes = AmberGameKit::Mac::ListRelayRoutes.new(rally_relay_settings).perform
    list_of_routes.should eq [AmberGameKit::Mac::RelayRoute.new("page", "wss://agentc.consulting/rally/ws")]
  end

  it "puts the TLS route first when the game runs a TLS listener" do
    list_of_routes = AmberGameKit::Mac::ListRelayRoutes.new(rally_relay_settings(8443)).perform
    list_of_routes.map(&.url).should eq ["wss://agentc.consulting:8443/rally/ws", "wss://agentc.consulting/rally/ws"]
    list_of_routes.map(&.name).should eq ["tls", "page"]
  end

  it "gives one route for a forced URL" do
    list_of_routes = AmberGameKit::Mac::ListRelayRoutes.new(rally_relay_settings(8443), "wss://localhost:3000/rally/ws").perform
    list_of_routes.should eq [AmberGameKit::Mac::RelayRoute.new("page", "wss://localhost:3000/rally/ws")]
  end
end

describe AmberGameKit::Mac::RelaySettings do
  describe ".from_public_url" do
    it "reads the host and base path from the page's address" do
      settings = rally_relay_settings
      settings.host.should eq "agentc.consulting"
      settings.base_path.should eq "/rally/"
      settings.game_identifier.should eq "pocket_rally"
    end

    it "ends a base path with a slash" do
      settings = AmberGameKit::Mac::RelaySettings.from_public_url(public_url: "https://example.com/game",
        tls_port: nil, game_identifier: "game", max_message_bytes: 1024)
      settings.base_path.should eq "/game/"
    end
  end
end

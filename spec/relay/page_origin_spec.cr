require "./spec_helper"
require "./web_socket_transport_spec"

# A game's page is on 443 and its direct socket goes to the TLS listener's
# port, so a browser's handshake there carries another origin than its Host.
# tooling/deploy.rb lists the page's origin in the release's production.yml;
# the fixture is the section it writes (held to that by
# tooling/spec/allow_page_origin_on_relay_spec.rb).
module PageOriginSpec
  DEPLOYED_SECTION = File.expand_path("../fixtures/relay/websockets_section.yml", __DIR__)
  PAGE_ORIGIN      = "https://games.example.com"

  # Runs the block with a relay whose `websockets:` settings are the ones a
  # deploy writes.
  def self.with_deployed_relay(&)
    websockets_settings = Amber.settings.websockets
    allowed_origins_before = websockets_settings.allowed_origins
    deployed = Amber::Configuration::AppConfig.from_yaml(File.read(DEPLOYED_SECTION)).websockets
    websockets_settings.allowed_origins = deployed.allowed_origins
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
    begin
      yield relay
    ensure
      relay.close
      websockets_settings.allowed_origins = allowed_origins_before
    end
  end

  # The status the TLS listener answers a browser's handshake with, sent from
  # a page at *origin* to the game's host on the TLS port.
  def self.handshake_status(relay : WebSocketTransportSpec::RelayOnBothListeners, origin : String) : HTTP::Status
    context = HTTP::Client::TLSClientContext.new
    context.ca_certificates = relay.ca_file
    io = HTTP::Client.open_tls_socket(TCPSocket.new("127.0.0.1", relay.tls_port), context, "localhost")
    begin
      headers = HTTP::Headers{"Host" => "games.example.com:#{relay.tls_port}", "Origin" => origin,
                              "Connection" => "Upgrade", "Upgrade" => "websocket",
                              "Sec-WebSocket-Version" => HTTP::WebSocket::Protocol::VERSION,
                              "Sec-WebSocket-Key" => Base64.strict_encode(Random::Secure.random_bytes(16))}
      HTTP::Request.new("GET", WebSocketTransportSpec::SOCKET_PATH, headers).to_io(io)
      io.flush
      HTTP::Client::Response.from_io(io, ignore_body: true).status
    ensure
      io.close
    end
  end
end

describe AmberGameKit::Relay::GameSocket do
  it "accepts a handshake on the TLS port from the game's page on 443" do
    PageOriginSpec.with_deployed_relay do |relay|
      PageOriginSpec.handshake_status(relay, PageOriginSpec::PAGE_ORIGIN).should eq(HTTP::Status::SWITCHING_PROTOCOLS)
    end
  end

  it "answers 403 to a handshake on the TLS port from another site, while the game's page gets in" do
    PageOriginSpec.with_deployed_relay do |relay|
      PageOriginSpec.handshake_status(relay, "https://another-site.example").should eq(HTTP::Status::FORBIDDEN)
      PageOriginSpec.handshake_status(relay, PageOriginSpec::PAGE_ORIGIN).should eq(HTTP::Status::SWITCHING_PROTOCOLS)
    end
  end
end

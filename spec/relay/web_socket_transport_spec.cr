require "./spec_helper"
require "file_utils"
require "../support/spec_certificate_chain"

# The TLS listener serves phones over HTTP/2 (RFC 8441 extended CONNECT) and
# HTTP/1.1 at once, through the same route, `GameSocket`, registry and caps.
#
# How the caps count: every WebSocket counts once, whichever protocol carries
# it. Several WebSocket streams on one HTTP/2 connection count one each, for
# `game_limits` (`max_connections_per_network`, per seated socket) and for the
# TLS listener's guard (`max_connections_per_visitor` and
# `max_open_connections`, which count requests in flight and live
# WebSockets), exactly as the same sockets over HTTP/1.1 do. Multiplexing
# therefore never lets one visitor hold more sockets than its caps allow.

Amber::Server.configure do
  pipeline :websocket_transport_spec do
  end

  routes :websocket_transport_spec do
    websocket "/sample_game/ws", AmberGameKit::Relay::GameSocket
  end
end

module WebSocketTransportSpec
  SOCKET_PATH  = "/sample_game/ws"
  WAIT_SECONDS = 5.seconds

  # A relay's two listeners on free loopback ports, with the kit's guard and
  # *registry*, serving `GameSocket` at `SOCKET_PATH`.
  class RelayOnBothListeners
    getter tls_port : Int32
    getter ca_file : String
    getter registry : AmberGameKit::Relay::Registry
    @serve : AmberGameKit::Relay::ServeOnPlainAndTlsListeners
    @directory : String

    def initialize(@registry : AmberGameKit::Relay::Registry, max_connections_per_visitor : Int32 = 24,
                   max_open_connections : Int32 = 320)
      @directory = File.tempname("kit-websocket-transport")
      chain = SpecCertificateChain.make(@directory)
      @ca_file = chain.ca_file
      AmberGameKit::Relay.install(@registry)
      tls_listener = AmberGameKit::Relay::TlsListenerSettings.new(host: "127.0.0.1", port: 0, key_file: chain.key_file, cert_file: chain.chain_file,
        max_connections_per_visitor: max_connections_per_visitor, max_open_connections: max_open_connections)
      @serve = AmberGameKit::Relay::ServeOnPlainAndTlsListeners.new(Amber::Server.instance, tls_listener, @registry, "127.0.0.1", 0)
      _plain_address, tls_address = @serve.bind_both_listeners
      @tls_port = tls_address.port
      server = @serve.http_server
      spawn { server.listen }
    end

    # A client that offers ALPN h2 and http/1.1, as a browser does, and
    # trusts the spec CA.
    def http2_client : Amber::HTTP2::Client
      context = ::Beryl::TLS::Context::Client.new
      context.ca_certificates = ca_file
      Amber::HTTP2::Client.new("localhost", tls_port, context)
    end

    # The protocol the TLS listener picks for a client that offers h2 first,
    # as every browser does.
    def negotiated_alpn_protocol : String?
      context = ::Beryl::TLS::Context::Client.new
      context.ca_certificates = ca_file
      context.alpn_protocols = ["h2", "http/1.1"]
      socket = ::Beryl::TLS::Socket::Client.new(TCPSocket.new("127.0.0.1", tls_port), context, sync_close: true, hostname: "localhost")
      begin
        socket.alpn_protocol
      ensure
        socket.close
      end
    end

    def close : Nil
      @serve.http_server.close
      FileUtils.rm_rf(@directory)
      AmberGameKit::Relay.forget_installed_registry_for_spec
    end
  end

  # One phone's socket, over either protocol, read through one channel.
  abstract class Phone
    getter list_of_messages = Channel(String?).new(64)

    abstract def say(text : String) : Nil

    # The next message, or nil once the socket closed or nothing came in time.
    def hear : String?
      select
      when message = list_of_messages.receive
        message
      when timeout(WAIT_SECONDS)
        nil
      end
    end

    # The next envelope of *kind*, skipping others; nil when none came.
    def hear_kind(kind : String) : AmberGameKit::Relay::Envelope?
      while message = hear
        envelope = AmberGameKit::Relay::Envelope.from_json(message)
        return envelope if envelope.kind == kind
      end
    end

    def say_envelope(envelope : AmberGameKit::Relay::Envelope) : Nil
      say(envelope.to_json)
    end
  end

  # A WebSocket that is one stream of an HTTP/2 connection.
  class Http2Phone < Phone
    getter session : Amber::HTTP2::Client::WebSocketSession

    def initialize(client : Amber::HTTP2::Client)
      @session = client.open_websocket(SOCKET_PATH)
      session = @session
      messages = list_of_messages
      spawn do
        while message = session.receive?
          messages.send(message.is_a?(String) ? message : String.new(message))
        end
        messages.send(nil)
      end
    end

    def say(text : String) : Nil
      session.send(text)
    end
  end

  # A WebSocket on its own HTTP/1.1 connection (an Upgrade over TLS that
  # offers no ALPN, so the listener answers in HTTP/1.1).
  class Http1Phone < Phone
    getter socket : HTTP::WebSocket

    def initialize(port : Int32, ca_file : String)
      @socket = HTTP::WebSocket.new(HTTP::WebSocket::Protocol.new(Http1Phone.open_upgraded_io(port, ca_file), masked: true))
      socket = @socket
      messages = list_of_messages
      socket.on_message { |message| messages.send(message) }
      socket.on_close { messages.send(nil) }
      spawn { socket.run }
    end

    def say(text : String) : Nil
      socket.send(text)
    end

    # TLS with no ALPN offer, then the RFC 6455 Upgrade; returns the TLS
    # socket the WebSocket frames run on.
    def self.open_upgraded_io(port : Int32, ca_file : String) : IO
      context = HTTP::Client::TLSClientContext.new
      context.ca_certificates = ca_file
      io = HTTP::Client.open_tls_socket(TCPSocket.new("127.0.0.1", port), context, "localhost")
      key = Base64.strict_encode(Random::Secure.random_bytes(16))
      headers = HTTP::Headers{"Host" => "localhost:#{port}", "Connection" => "Upgrade", "Upgrade" => "websocket",
                              "Sec-WebSocket-Version" => HTTP::WebSocket::Protocol::VERSION, "Sec-WebSocket-Key" => key}
      HTTP::Request.new("GET", SOCKET_PATH, headers).to_io(io)
      io.flush
      response = HTTP::Client::Response.from_io(io, ignore_body: true)
      raise "HTTP/1.1 upgrade answered #{response.status_code}" unless response.status.switching_protocols?
      io
    end
  end
end

describe AmberGameKit::Relay::ServeOnPlainAndTlsListeners do
  it "offers ALPN h2 on the TLS listener and serves a phone's WebSocket as an HTTP/2 stream" do
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
    client = relay.http2_client
    begin
      host = WebSocketTransportSpec::Http2Phone.new(client)
      client.protocol.should eq(Amber::HTTP2::Client::Protocol::HTTP2)
      host.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
      welcome = host.hear_kind("welcome").should_not be_nil
      welcome.code.size.should eq(4)
      relay.registry.room_count.should eq(1)
    ensure
      client.close
      relay.close
    end
  end

  it "relays between a phone on HTTP/2 and a phone on HTTP/1.1 in the same room" do
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
    client = relay.http2_client
    begin
      host = WebSocketTransportSpec::Http2Phone.new(client)
      host.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
      code = host.hear_kind("welcome").should_not(be_nil).code
      guest = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
      guest.say_envelope(AmberGameKit::Relay::Envelope.new("join", code, "guest"))
      guest.hear_kind("welcome").should_not(be_nil).role.should eq("guest")
      host.hear_kind("peer_joined").should_not be_nil

      host.say_envelope(AmberGameKit::Relay::Envelope.new("position", body: %([1,2,3])))
      guest.hear_kind("position").should_not(be_nil).player_id.should eq("host")
      guest.say_envelope(AmberGameKit::Relay::Envelope.new("position", body: %([4,5,6])))
      host.hear_kind("position").should_not(be_nil).player_id.should eq("guest")
    ensure
      client.close
      relay.close
    end
  end

  it "counts each WebSocket stream of one HTTP/2 connection against game_limits' max_connections_per_network, as separate HTTP/1.1 sockets count" do
    registry = spec_registry(AmberGameKit::Relay::GameLimits.new(max_connections_per_network: 2))
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(registry)
    client = relay.http2_client
    begin
      first = WebSocketTransportSpec::Http2Phone.new(client)
      first.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
      first.hear_kind("welcome").should_not be_nil
      second = WebSocketTransportSpec::Http2Phone.new(client)
      second.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host-2", world_identifier: "world-2", body: "{}"))
      second.hear_kind("welcome").should_not be_nil
      # The third stream on the same connection is the network's third socket:
      # Amber closes it before it is seated.
      third = WebSocketTransportSpec::Http2Phone.new(client)
      third.hear.should be_nil
      third.session.closed?.should be_true
      # So is a fourth socket over HTTP/1.1 from the same network.
      fourth = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
      fourth.hear.should be_nil
      relay.registry.room_count.should eq(2)
    ensure
      client.close
      relay.close
    end
  end

  it "counts each WebSocket stream of one HTTP/2 connection against the TLS listener's max_connections_per_visitor" do
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry, max_connections_per_visitor: 2)
    client = relay.http2_client
    begin
      2.times { WebSocketTransportSpec::Http2Phone.new(client) }
      error = expect_raises(Amber::HTTP2::Client::WebSocketRefusedError) { WebSocketTransportSpec::Http2Phone.new(client) }
      error.message.to_s.should contain("429")
    ensure
      client.close
      relay.close
    end
  end

  describe "#list_of_tls_alpn_protocols" do
    it "negotiates h2 with a client that offers h2 first while HTTP/2 and extended CONNECT are on" do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      begin
        relay.negotiated_alpn_protocol.should eq("h2")
      ensure
        relay.close
      end
    end

    it "negotiates http/1.1 with a client that offers h2 first when server.http2.enabled is false" do
      http2_settings = Amber.settings.server.http2
      was_http2_enabled = http2_settings.enabled?
      http2_settings.enabled = false
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      begin
        relay.negotiated_alpn_protocol.should eq("http/1.1")
      ensure
        http2_settings.enabled = was_http2_enabled
        relay.close
      end
    end

    it "negotiates http/1.1 with a client that offers h2 first when server.http2.extended_connect is false" do
      http2_settings = Amber.settings.server.http2
      was_extended_connect_allowed = http2_settings.allows_extended_connect?
      http2_settings.allows_extended_connect = false
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      begin
        relay.negotiated_alpn_protocol.should eq("http/1.1")
      ensure
        http2_settings.allows_extended_connect = was_extended_connect_allowed
        relay.close
      end
    end
  end

  it "falls back to HTTP/1.1 WebSockets when server.http2.extended_connect is false" do
    http2_settings = Amber.settings.server.http2
    was_extended_connect_allowed = http2_settings.allows_extended_connect?
    http2_settings.allows_extended_connect = false
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
    client = relay.http2_client
    begin
      expect_raises(Amber::HTTP2::Client::ExtendedConnectUnavailableError) { WebSocketTransportSpec::Http2Phone.new(client) }
      phone = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
      phone.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
      phone.hear_kind("welcome").should_not be_nil
    ensure
      http2_settings.allows_extended_connect = was_extended_connect_allowed
      client.close
      relay.close
    end
  end
end

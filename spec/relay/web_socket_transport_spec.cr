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
    getter plain_port : Int32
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
      begin
        plain_address, tls_address = @serve.bind_both_listeners
      rescue error
        # A listener bound before the error stays open until the server closes.
        @serve.http_server.close
        FileUtils.rm_rf(@directory)
        AmberGameKit::Relay.forget_installed_registry_for_spec
        raise error
      end
      @plain_port = plain_address.port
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

    def close : Nil
      socket.close
    end

    # TLS with no ALPN offer, then the RFC 6455 Upgrade; returns the TLS
    # socket the WebSocket frames run on. *receive_buffer_bytes* shrinks the
    # client's kernel receive buffer, so a client that stops reading pushes
    # back on the relay sooner; such a client is read by the spec itself, so
    # a read that waits `WAIT_SECONDS` fails instead of hanging the run.
    def self.open_upgraded_io(port : Int32, ca_file : String, receive_buffer_bytes : Int32? = nil) : IO
      context = HTTP::Client::TLSClientContext.new
      context.ca_certificates = ca_file
      tcp_socket = TCPSocket.new("127.0.0.1", port)
      if receive_buffer_bytes
        tcp_socket.recv_buffer_size = receive_buffer_bytes
        tcp_socket.read_timeout = WAIT_SECONDS
      end
      io = HTTP::Client.open_tls_socket(tcp_socket, context, "localhost")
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

  # A guest on its own HTTP/1.1 WebSocket that reads only when the spec
  # reads, so the spec can stop reading while the relay keeps sending.
  class Http1PhoneThatReadsOnRequest
    getter protocol : HTTP::WebSocket::Protocol
    @buffer = Bytes.new(65_536)

    def initialize(port : Int32, ca_file : String, receive_buffer_bytes : Int32)
      @protocol = HTTP::WebSocket::Protocol.new(Http1Phone.open_upgraded_io(port, ca_file, receive_buffer_bytes), masked: true)
    end

    def say_envelope(envelope : AmberGameKit::Relay::Envelope) : Nil
      protocol.send(envelope.to_json)
    end

    # The next envelope of *kind*, skipping others; nil once the socket closed,
    # failed or stayed silent for `WAIT_SECONDS`.
    def read_kind(kind : String) : AmberGameKit::Relay::Envelope?
      message = IO::Memory.new
      loop do
        frame_info = protocol.receive(@buffer)
        return nil if frame_info.opcode.close?
        message.write(@buffer[0, frame_info.size])
        next unless frame_info.final
        if frame_info.opcode.text?
          envelope = AmberGameKit::Relay::Envelope.from_json(message.to_s)
          return envelope if envelope.kind == kind
        end
        message.clear
      end
    rescue IO::Error
      nil
    end
  end

  # How long a spec waits to see a connection closed before it calls the
  # connection held open.
  CLOSE_WAIT_SECONDS = 5.seconds

  # Sets Amber's `server:` connection settings for one spec (0 turns each
  # off) and puts the earlier values back after it. `BuildHTTPServer` reads
  # them when a relay is built, so build the relay inside the block.
  def self.with_server_limits(*, keep_alive_seconds : Int32 = 0, request_head_seconds : Int32 = 0,
                              request_body_seconds : Int32 = 0, write_seconds : Int32 = 0,
                              max_connections : Int32 = 0, &) : Nil
    server_settings = Amber.settings.server
    saved_keep_alive_seconds = server_settings.keep_alive_timeout_seconds
    saved_request_head_seconds = server_settings.request_head_timeout_seconds
    saved_request_body_seconds = server_settings.request_body_timeout_seconds
    saved_write_seconds = server_settings.write_timeout_seconds
    saved_max_connections = server_settings.max_connections
    server_settings.keep_alive_timeout_seconds = keep_alive_seconds
    server_settings.request_head_timeout_seconds = request_head_seconds
    server_settings.request_body_timeout_seconds = request_body_seconds
    server_settings.write_timeout_seconds = write_seconds
    server_settings.max_connections = max_connections
    begin
      yield
    ensure
      server_settings.keep_alive_timeout_seconds = saved_keep_alive_seconds
      server_settings.request_head_timeout_seconds = saved_request_head_seconds
      server_settings.request_body_timeout_seconds = saved_request_body_seconds
      server_settings.write_timeout_seconds = saved_write_seconds
      server_settings.max_connections = saved_max_connections
    end
  end

  # A plain HTTP/1.1 connection to *port* that has had one answer and now
  # sits idle, as a keep-alive connection between requests does.
  def self.open_idle_plain_connection(port : Int32) : IO
    socket = TCPSocket.new("127.0.0.1", port)
    socket.read_timeout = CLOSE_WAIT_SECONDS
    read_one_answer(socket, port)
  end

  # The same over TLS on the TLS listener, offering no ALPN, so HTTP/1.1.
  def self.open_idle_tls_connection(port : Int32, ca_file : String) : IO
    socket = TCPSocket.new("127.0.0.1", port)
    socket.read_timeout = CLOSE_WAIT_SECONDS
    context = HTTP::Client::TLSClientContext.new
    context.ca_certificates = ca_file
    read_one_answer(HTTP::Client.open_tls_socket(socket, context, "localhost"), port)
  end

  private def self.read_one_answer(io : IO, port : Int32) : IO
    HTTP::Request.new("GET", "/no-such-page", HTTP::Headers{"Host" => "localhost:#{port}"}).to_io(io)
    io.flush
    response = HTTP::Client::Response.from_io(io)
    raise "the first request closed the connection (#{response.status_code})" unless response.keep_alive?
    io
  end

  # Seconds until the server closed *io*, or nil when it still held it open
  # after `CLOSE_WAIT_SECONDS`.
  def self.seconds_until_closed(io : IO) : Float64?
    started_at = Time.instant
    begin
      io.read_byte
    rescue error
      return nil if error.is_a?(IO::TimeoutError)
      # Any other error is the close: the reaper shuts the socket down
      # without TLS close_notify, so a TLS read can fail rather than see EOF.
    end
    (Time.instant - started_at).total_seconds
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

  it "keeps no listener route for a connection refused past max_connections_per_network" do
    registry = spec_registry(AmberGameKit::Relay::GameLimits.new(max_connections_per_network: 1))
    relay = WebSocketTransportSpec::RelayOnBothListeners.new(registry)
    begin
      admitted = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
      admitted.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
      admitted.hear_kind("welcome").should_not be_nil
      refused = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
      refused.hear.should be_nil
      refused.socket.closed?.should be_true
      registry.listener_route_count_for_spec.should eq(1)
    ensure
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

# Both listeners are bound on the one server Amber's `BuildHTTPServer` builds
# from the `server:` settings, so they are held to Amber's HTTP/1.1 limits as
# `Amber::Server.start` holds its own listener.
describe "the relay's listeners under Amber's server: limits" do
  it "closes an idle HTTP/1.1 keep-alive connection on either listener at server.keep_alive_timeout_seconds" do
    WebSocketTransportSpec.with_server_limits(keep_alive_seconds: 1) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      begin
        plain_connection = WebSocketTransportSpec.open_idle_plain_connection(relay.plain_port)
        tls_connection = WebSocketTransportSpec.open_idle_tls_connection(relay.tls_port, relay.ca_file)
        plain_seconds = WebSocketTransportSpec.seconds_until_closed(plain_connection).should_not be_nil
        tls_seconds = WebSocketTransportSpec.seconds_until_closed(tls_connection).should_not be_nil
        # The reaper scans every 250 ms; the TLS connection was idle while the
        # plain one was being watched, so it may close sooner.
        plain_seconds.should be >= 0.8
        plain_seconds.should be < 2.5
        tls_seconds.should be < 2.5
      ensure
        relay.close
      end
    end
  end

  # Its writes finish at once; the slow-reader spec below covers the write deadline.
  it "keeps an open HTTP/1.1 WebSocket relaying past the keep-alive, head and body deadlines that close an idle connection" do
    WebSocketTransportSpec.with_server_limits(keep_alive_seconds: 1, request_head_seconds: 1, request_body_seconds: 1, write_seconds: 1) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      begin
        host = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
        host.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
        code = host.hear_kind("welcome").should_not(be_nil).code
        idle_connection = WebSocketTransportSpec.open_idle_tls_connection(relay.tls_port, relay.ca_file)
        WebSocketTransportSpec.seconds_until_closed(idle_connection).should_not be_nil
        sleep 2.seconds

        guest = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
        guest.say_envelope(AmberGameKit::Relay::Envelope.new("join", code, "guest"))
        guest.hear_kind("welcome").should_not be_nil
        host.hear_kind("peer_joined").should_not be_nil
        host.say_envelope(AmberGameKit::Relay::Envelope.new("position", body: %([1,2,3])))
        guest.hear_kind("position").should_not(be_nil).player_id.should eq("host")
      ensure
        relay.close
      end
    end
  end

  # A write deadline only matters to a write that blocks: here the guest
  # stops reading while the host sends more than the sockets buffer, so the
  # relay's writes to the guest wait on it for longer than write_timeout.
  # Were a write deadline to reach an upgraded socket, the relay would cut
  # the guest and it would miss snapshots.
  it "lets a relay write to an HTTP/1.1 WebSocket wait past server.write_timeout_seconds while its client stops reading, then delivers every frame" do
    snapshot_allowance = AmberGameKit::Relay::MessageKindOverride.new(messages_per_second: 10_000.0, burst: 10_000)
    game_limits = AmberGameKit::Relay::GameLimits.new(messages_per_second: 10_000, message_burst: 10_000,
      message_kind_overrides: {"snapshot" => snapshot_allowance})
    snapshot_count = 300
    # About 6 MB in all, past any loopback socket buffer on macOS or Linux.
    snapshot_body = %({"pad":"#{"w" * 20_000}"})
    WebSocketTransportSpec.with_server_limits(write_seconds: 1) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry(game_limits))
      begin
        host = WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
        host.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
        code = host.hear_kind("welcome").should_not(be_nil).code
        guest = WebSocketTransportSpec::Http1PhoneThatReadsOnRequest.new(relay.tls_port, relay.ca_file, receive_buffer_bytes: 8_192)
        guest.say_envelope(AmberGameKit::Relay::Envelope.new("join", code, "guest"))
        guest.read_kind("welcome").should_not be_nil
        host.hear_kind("peer_joined").should_not be_nil

        # The guest reads nothing from here until the pause ends.
        host_finished_sending = Channel(Nil).new(1)
        spawn do
          (1..snapshot_count).each do |world_order|
            host.say_envelope(AmberGameKit::Relay::Envelope.new("snapshot", body: snapshot_body, world_order: world_order.to_i64))
          end
          host_finished_sending.send(nil)
        end
        sleep 3.seconds

        list_of_world_orders_received = [] of Int64
        while list_of_world_orders_received.size < snapshot_count
          snapshot = guest.read_kind("snapshot")
          break unless snapshot
          list_of_world_orders_received << snapshot.world_order
        end
        list_of_world_orders_received.should eq((1_i64..snapshot_count.to_i64).to_a)
        select
        when host_finished_sending.receive
        when timeout(WebSocketTransportSpec::WAIT_SECONDS)
          fail "the host was still sending after the guest had read every snapshot"
        end
      ensure
        relay.close
      end
    end
  end

  it "keeps a WebSocket on an HTTP/2 stream relaying past the HTTP/1.1 deadlines that close an idle connection" do
    WebSocketTransportSpec.with_server_limits(keep_alive_seconds: 1, request_head_seconds: 1, request_body_seconds: 1, write_seconds: 1) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      client = relay.http2_client
      begin
        host = WebSocketTransportSpec::Http2Phone.new(client)
        client.protocol.should eq(Amber::HTTP2::Client::Protocol::HTTP2)
        host.say_envelope(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}"))
        code = host.hear_kind("welcome").should_not(be_nil).code
        idle_connection = WebSocketTransportSpec.open_idle_tls_connection(relay.tls_port, relay.ca_file)
        WebSocketTransportSpec.seconds_until_closed(idle_connection).should_not be_nil
        sleep 2.seconds

        guest = WebSocketTransportSpec::Http2Phone.new(client)
        guest.say_envelope(AmberGameKit::Relay::Envelope.new("join", code, "guest"))
        guest.hear_kind("welcome").should_not be_nil
        host.hear_kind("peer_joined").should_not be_nil
        host.say_envelope(AmberGameKit::Relay::Envelope.new("position", body: %([1,2,3])))
        guest.hear_kind("position").should_not(be_nil).player_id.should eq("host")
      ensure
        client.close
        relay.close
      end
    end
  end

  it "holds a connection past server.max_connections in the listen backlog until an open one closes" do
    # Each of the two listeners holds a slot while it waits to accept, so
    # with 3 the plain listener serves 2 connections at once. The TLS
    # listener's cap of 1 leaves the plain listener its slot (kit#41).
    WebSocketTransportSpec.with_server_limits(max_connections: 3) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry, max_open_connections: 1)
      begin
        first = WebSocketTransportSpec.open_idle_plain_connection(relay.plain_port)
        WebSocketTransportSpec.open_idle_plain_connection(relay.plain_port)
        third_connection_or_its_error = Channel(IO | Exception).new(1)
        spawn do
          third_connection_or_its_error.send(WebSocketTransportSpec.open_idle_plain_connection(relay.plain_port))
        rescue error
          third_connection_or_its_error.send(error)
        end
        select
        when early = third_connection_or_its_error.receive
          fail "the third connection was served while two held every free slot (#{early.class})"
        when timeout(1.second)
        end

        first.close
        select
        when third = third_connection_or_its_error.receive
          third.should be_a(IO)
        when timeout(WebSocketTransportSpec::WAIT_SECONDS)
          fail "the third connection was still waiting after an open one closed"
        end
      ensure
        relay.close
      end
    end
  end

  # kit#41: with the TLS listener's cap at server.max_connections - 2, a full
  # TLS crowd leaves one slot for the TLS listener to turn the next phone
  # away and one for the plain listener, so the 443 route and health keep
  # answering, request after request.
  it "keeps answering on the plain listener and turns the next TLS phone away when the TLS listener is full at server.max_connections - 2" do
    WebSocketTransportSpec.with_server_limits(max_connections: 4) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry, max_open_connections: 2)
      begin
        list_of_phones = Array.new(2) { WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file) }
        next_phone_answer = Channel(String).new(1)
        spawn do
          WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
          next_phone_answer.send("served")
        rescue error
          next_phone_answer.send(error.message.to_s)
        end
        select
        when answer = next_phone_answer.receive
          answer.should eq("HTTP/1.1 upgrade answered 429")
        when timeout(WebSocketTransportSpec::WAIT_SECONDS)
          fail "the TLS phone past the listener's cap got no answer"
        end

        3.times do |attempt|
          plain_answer = Channel(IO | Exception).new(1)
          spawn do
            plain_answer.send(WebSocketTransportSpec.open_idle_plain_connection(relay.plain_port))
          rescue error
            plain_answer.send(error)
          end
          select
          when connection = plain_answer.receive
            connection.should be_a(IO)
            connection.close if connection.is_a?(IO)
          when timeout(WebSocketTransportSpec::WAIT_SECONDS)
            fail "plain request #{attempt + 1} got no answer while the TLS listener was full"
          end
        end
        list_of_phones.each(&.close)
      ensure
        relay.close
      end
    end
  end

  it "refuses to bind both listeners when tls_listener.max_open_connections leaves the plain listener no slot" do
    WebSocketTransportSpec.with_server_limits(max_connections: 4) do
      expect_raises(AmberGameKit::Relay::SettingsRefused, /tls_listener.max_open_connections is 3, above 2/) do
        WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry, max_open_connections: 3)
      end
    end
  end

  it "refuses to bind both listeners when server.max_connections is below the two slots they hold while waiting" do
    WebSocketTransportSpec.with_server_limits(max_connections: 1) do
      error = expect_raises(Amber::Exceptions::ConfigurationError) do
        WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry)
      end
      error.message.to_s.should contain("max_connections")
    end
  end

  it "runs the guard before Amber's handler with the limits on, so a visitor past its open connections gets 429 instead of a WebSocket" do
    WebSocketTransportSpec.with_server_limits(keep_alive_seconds: 1, request_head_seconds: 1, max_connections: 10) do
      relay = WebSocketTransportSpec::RelayOnBothListeners.new(spec_registry, max_connections_per_visitor: 1, max_open_connections: 8)
      begin
        WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
        error = expect_raises(Exception, /HTTP\/1.1 upgrade answered 429/) do
          WebSocketTransportSpec::Http1Phone.new(relay.tls_port, relay.ca_file)
        end
        error.message.to_s.should contain("429")
      ensure
        relay.close
      end
    end
  end
end

# Opens simulated co-op games against a running kit relay and adds more until
# the relay strains: p95 delivery latency past its limit, or the relay (plus
# Caddy when there is one) using 80% of one core. Each game is a host phone
# and three guest phones (a kit room seats four), speaking the kit relay's
# protocol: the host sends `open` with its world id and world, each guest
# sends `join` with the welcome's code, then the host sends `snapshot` and
# every phone sends `position`.
#
#   crystal-alpha build --release -Dpreview_mt -Dexecution_context lib/amber_game_kit/tooling/relay_load/relay_load_main.cr -o build/relay_load
#   build/relay_load --url ws://127.0.0.1:4232/sample_game/ws --relay-pid 1234 --form keyed
#
# Every position, world and signal carries the generator's send time (`t`, in
# ms on one monotonic clock), so a receiving socket measures delivery latency
# directly.
#
# This file is the generator; the command (options, exit status) is
# relay_load_main.cr, so specs can require this file without starting a run.
#
# Each socket is opened by the generator itself, with TCP_NODELAY set as
# browsers set it on their WebSockets (`--tcp-nodelay on`, the default);
# `--tcp-nodelay off` leaves Nagle on, as `HTTP::WebSocket.new(host, ...)` does.
#
# Tokens: every phone keeps the `seat_token` its `welcome` carried, and the
# host keeps the `reopen_token` from `welcome`, `role` and `reopen_token`. A
# phone whose socket closes while the run goes on comes back as
# web/kit/relay_link.js does: a guest `join`s with its seat token, a host
# `open`s its code with its reopen token (and is seated as a guest when the
# relay handed the host role on meanwhile). A phone answers `role` by taking
# up the host's sending. Kinds the generator has no use for are ignored.
#
# `--p2p direct` (or `turn`) plays phones whose direct links open: the host
# offers each guest a link when the relay introduces it (`peer_joined`), both
# ends trade an answer and candidate batches as `direct_link_signal`
# envelopes (body `{signal, data}`, as web/kit/direct_links.js sends them),
# the guest reports `rtc_status` and `rtc_open_time`, and from then on its
# positions go over the (simulated) channel instead of the relay, which stops
# sending it `snapshot` and `position`. World snapshots still go to the
# relay, paced by channel state (see Snapshots below).
#
# Failed links, as web/kit/direct_links.js plays them:
# - `--relay-only-screen-share F` counts guests: each stays relay-fed with
#   probability F (spread evenly through the ramp).
# - `--relay-only-share F` counts games: no guest in the game opens a link.
# A failing guest trades the offer, answer and candidates; after 4 s the host
# sends a closed offer and, only with `--turn on`, retries through TURN once.
# While any guest in a game is relay-fed the host sends its own position.
#
# `--turn off` (the production setting: no STUN or TURN server) means host
# (mDNS) candidates only and no TURN retry.
#
# Snapshots: `--snapshots-per-second` while any guest in the game is
# relay-fed, `--snapshots-per-second-all-channel` while every guest is on a
# channel (a backup snapshot at most once a second, planter growth in 24ths).
#
# `--transport h2` opens each phone's socket as a browser does over HTTP/2:
# one HTTP/2 connection per phone (one tab, one connection), TLS 1.3 with
# ALPN h2 (Amber's HTTP/2 client on Beryl), and the WebSocket as an RFC 8441
# extended CONNECT stream of it. A relay that answers in HTTP/1.1 or offers
# no extended CONNECT gets the phone over an HTTP/1.1 Upgrade instead, as a
# browser falls back. `--phones-per-connection N` puts N phones' streams on
# one connection (a multiplexing diagnostic; browsers never do this across
# tabs). Every step line carries `transport`: "h2" when every socket of the
# run so far ran over HTTP/2, otherwise "h1".
#
# Amber's HTTP/2 client comes from the relay's lib/ (amber, mica, beryl), so
# build from a game's relay folder (the command above) or with that lib/ on
# CRYSTAL_PATH.
require "http/web_socket"
require "json"
require "log"
require "amber/http2/client"
# The client speaks TLS only once Amber::TLS::Backend exists (amber/tls);
# amber/http2/client/tls alone compiles but raises TLSNotCompiledIn at the
# first connection.
require "amber/tls"

module RelayLoad
  Log   = ::Log.for(self)
  START = Time.instant

  # Toolchains from 1.22.3-incremental-4 on speak TLS through Beryl in the
  # standard library (`HTTP::Client::TLSClientContext`, TLS 1.3 only);
  # older ones, and `-Duse_openssl` builds, through OpenSSL.
  {% if HTTP::Client.has_constant?(:TLSClientContext) && !flag?(:use_openssl) %}
    alias TLSFailure = Crystal::Beryl::TLS::Error
  {% else %}
    alias TLSFailure = OpenSSL::SSL::Error
  {% end %}

  # TLS 1.3 only, with the relay's certificate checked against the CA file
  # the run names (`--ca-file`: the test Caddy's internal root, or the
  # self-signed certificate the relay serves on Beryl), or against the
  # default roots when there is none.
  def self.tls_context(ca_file : String)
    {% if HTTP::Client.has_constant?(:TLSClientContext) && !flag?(:use_openssl) %}
      context = HTTP::Client::TLSClientContext.new
      context.ca_certificates = ca_file unless ca_file.empty?
      context
    {% else %}
      context = OpenSSL::SSL::Context::Client.new
      context.add_options(OpenSSL::SSL::Options::NO_TLS_V1_2)
      context.ca_certificates = ca_file unless ca_file.empty?
      context
    {% end %}
  end

  # Opens a WebSocket the way a browser does: over a TCPSocket this generator
  # opens itself, with TCP_NODELAY set when `tcp_nodelay` is true (browsers
  # set it on every WebSocket), wrapped in TLS for wss://, then the RFC 6455
  # client handshake. `HTTP::WebSocket.new(host, path, ...)` opens its socket
  # inside the standard library, which leaves Nagle on, so its small frames
  # wait for the relay's delayed ACK.
  def self.open_websocket(uri : URI, ca_file : String, tcp_nodelay : Bool) : HTTP::WebSocket
    host = uri.host || "127.0.0.1"
    is_tls = uri.scheme == "wss"
    port = uri.port || (is_tls ? 443 : 80)
    tcp_socket = TCPSocket.new(host, port)
    tcp_socket.tcp_nodelay = tcp_nodelay
    io = is_tls ? wrap_in_tls(tcp_socket, ca_file, host) : tcp_socket
    begin
      perform_client_handshake(io, host, port, uri.path.empty? ? "/" : uri.path)
    rescue error
      io.close
      raise error
    end
    HTTP::WebSocket.new(HTTP::WebSocket::Protocol.new(io, masked: true))
  end

  def self.wrap_in_tls(tcp_socket : TCPSocket, ca_file : String, host : String) : IO
    {% if HTTP::Client.has_constant?(:TLSClientContext) && !flag?(:use_openssl) %}
      HTTP::Client.open_tls_socket(tcp_socket, tls_context(ca_file), host)
    {% else %}
      OpenSSL::SSL::Socket::Client.new(tcp_socket, context: tls_context(ca_file), sync_close: true, hostname: host)
    {% end %}
  rescue error
    tcp_socket.close
    raise error
  end

  # The client half of the RFC 6455 opening handshake, as the standard
  # library's `HTTP::WebSocket::Protocol.new(host, path, ...)` sends it.
  def self.perform_client_handshake(io : IO, host : String, port : Int32, path : String) : Nil
    random_key = Base64.strict_encode(StaticArray(UInt8, 16).new { rand(256).to_u8 })
    headers = HTTP::Headers{
      "Host"                  => "#{host}:#{port}",
      "Connection"            => "Upgrade",
      "Upgrade"               => "websocket",
      "Sec-WebSocket-Version" => HTTP::WebSocket::Protocol::VERSION,
      "Sec-WebSocket-Key"     => random_key,
    }
    HTTP::Request.new("GET", path, headers).to_io(io)
    io.flush
    response = HTTP::Client::Response.from_io(io, ignore_body: true)
    unless response.status.switching_protocols?
      raise Socket::Error.new("Handshake got denied. Status code was #{response.status.code}.")
    end
    unless response.headers["Sec-WebSocket-Accept"]? == HTTP::WebSocket::Protocol.key_challenge(random_key)
      raise Socket::Error.new("Handshake got denied. Server did not verify WebSocket challenge.")
    end
  end

  # The TLS context of an HTTP/2 phone: TLS 1.3 on Beryl (Amber's client
  # offers ALPN h2 and http/1.1 on it), trusting the CA file when the run
  # names one, else the Mozilla roots.
  def self.http2_tls_context(ca_file : String) : ::Beryl::TLS::Context::Client
    context = ::Beryl::TLS::Context::Client.new
    context.ca_certificates = ca_file unless ca_file.empty?
    context
  end

  # Opens phone *phone_number*'s socket over the run's transport. With
  # `--transport h2` the WebSocket is an extended CONNECT stream of the
  # phone's HTTP/2 connection from *pool*; a relay that answers in HTTP/1.1
  # or without extended CONNECT gets an HTTP/1.1 Upgrade instead, as a
  # browser falls back. The socket's transport is counted in *traffic_log*.
  def self.open_phone_socket(settings : RunSettings, traffic_log : TrafficLog, pool : Http2ConnectionPool,
                             phone_number : Int32) : PhoneSocket
    uri = URI.parse(settings.relay_url)
    socket = if settings.transport.http2?
               open_http2_phone_socket(settings, pool, phone_number, uri)
             else
               Http1PhoneSocket.new(open_websocket(uri, settings.ca_file, settings.tcp_nodelay?))
             end
    traffic_log.record_socket_opened(socket.transport)
    socket
  end

  private def self.open_http2_phone_socket(settings : RunSettings, pool : Http2ConnectionPool, phone_number : Int32,
                                           uri : URI) : PhoneSocket
    client = pool.client_for(phone_number)
    path = uri.path.presence || "/"
    begin
      Http2PhoneSocket.new(client.open_websocket(path), client, pool.owns_whole_connection?)
    rescue Amber::HTTP2::Client::ExtendedConnectUnavailableError
      Http1PhoneSocket.new(open_websocket(uri, settings.ca_file, settings.tcp_nodelay?))
    end
  end

  # Whether *error* ends a phone for good rather than sending it to rejoin:
  # the relay broke the WebSocket protocol on its HTTP/2 stream
  # (`WebSocketProtocolError`). A rejoin would hide that fault from the step,
  # so the phone counts in `phones_gone` instead. A `StreamClosedError` is
  # not one: Amber's client raises it when this side already released the
  # stream (a reader that saw the relay end it, say), so the phone rejoins
  # as it would after an HTTP/1.1 socket closed.
  def self.loses_the_phone?(error : Exception) : Bool
    error.is_a?(Amber::HTTP2::Client::WebSocketProtocolError)
  end

  def self.milliseconds_since_start : Float64
    (Time.instant - START).total_milliseconds
  end

  DEFAULT_SNAPSHOTS_PER_SECOND             = 2.61
  DEFAULT_SNAPSHOTS_PER_SECOND_ALL_CHANNEL = 0.86
  DEFAULT_SNAPSHOT_RATES_SOURCE            = "defaults: rates.md, gr1/snapshot-rate client (planter growth in 24ths, commit 07c064b), active play"
  # The position bodies `--form` names.
  LIST_OF_POSITION_FORMS = %w[keyed compact]

  # What one run is asked to do.
  class RunSettings
    property relay_url : String = "ws://127.0.0.1:4232/sample_game/ws"
    # The place every simulated phone walks in (the game's own place name).
    property place_name : String = "start"
    property relay_pid : Int64 = 0
    property caddy_pid : Int64 = 0
    # CA certificates that vouch for a wss:// relay; "" uses the system roots.
    property ca_file : String = ""
    # Whether each generator socket sets TCP_NODELAY, as browsers do on
    # their WebSockets (`--tcp-nodelay on`, the default).
    property? tcp_nodelay : Bool = true
    # `--transport`: HTTP/1.1 Upgrades (the default, AC5's) or extended
    # CONNECT streams of HTTP/2 connections.
    property transport : Transport = Transport::Http1
    # `--phones-per-connection`: phones whose HTTP/2 streams share one
    # connection (1, the default, is one connection a phone, as browsers).
    property phones_per_connection : Int32 = 1
    # With `--transport h2`, the largest message a phone takes from the relay
    # (Amber's client default unless set). A larger one is a WebSocket
    # protocol error, and that phone is lost.
    property max_relay_message_bytesize : Int64 = Amber::HTTP2::Client::DEFAULT_MAX_RESPONSE_BODY_BYTESIZE
    # keyed: a JSON object `position` body at 12.5 a second.
    # compact: a JSON array `position` body at 6 a second.
    property position_form : String = "keyed"
    property positions_per_second : Float64 = 12.5
    # The host's world rate to the relay while any guest in its game is
    # relay-fed, and while every guest is on a channel: active play as
    # measured in headless Chrome (GR1 p2p-load client-rate/rates.md, planter growth in 24ths).
    property snapshots_per_second : Float64 = DEFAULT_SNAPSHOTS_PER_SECOND
    property snapshots_per_second_all_channel : Float64 = DEFAULT_SNAPSHOTS_PER_SECOND_ALL_CHANNEL
    # Where the two snapshot rates came from, written into the report.
    property snapshot_rates_source : String = DEFAULT_SNAPSHOT_RATES_SOURCE
    property world_bytes : Int32 = 2500
    property step_seconds : Int32 = 20
    property warmup_seconds : Int32 = 5
    # The delay a position is allowed by design (the relay's tick), on top of
    # the 100 ms limit.
    property position_allowance_ms : Float64 = 0.0
    property latency_limit_ms : Float64 = 100.0
    # The ramp stops at a step whose 99th-percentile delivery (positions and
    # worlds together) passes this; 0 leaves it out.
    property delivery_p99_limit_ms : Float64 = 0.0
    # Whether the ramp stops at a step in which any relayed position or world
    # went missing.
    property? strains_on_message_loss : Bool = false
    # How long after a step the generator waits before counting the
    # deliveries still missing (`messages_undelivered`).
    property drain_seconds : Float64 = 1.0
    # The relay plus Caddy (when there is one), as a share of one core.
    property cpu_limit_percent : Float64 = 80.0
    # The generator's own CPU (all threads) past which it, not the relay, is
    # the limit: 90% of its worker threads.
    property generator_cpu_limit_percent : Float64 = 540.0
    property list_of_game_steps : Array(Int32) = [5, 10, 20, 40, 60, 80, 100, 120, 160, 200, 240, 300, 360, 420, 500]
    property worker_count : Int32 = 6
    property report_path : String = ""
    # Whether each report line is echoed to standard output as well.
    property? is_echoing_report_lines : Bool = true
    # off: every guest on the relay (no signaling). direct or turn: links
    # open and the guests report that path in `rtc_status`.
    property p2p_mode : P2pMode = P2pMode::Off
    # Whether the deployment hands out STUN and TURN servers (production:
    # none). Without them links gather host candidates only and a failed link
    # gets no TURN retry.
    property? has_turn_servers : Bool = false
    # The share of games, in p2p modes, in which no link opens.
    property relay_only_share : Float64 = 0.0
    # The share of guests, in p2p modes, whose link never opens.
    property relay_only_screen_share : Float64 = 0.0
    # Added to every game number, so several generator processes against one
    # relay use distinct player ids and world ids.
    property game_offset : Int32 = 0

    def compact? : Bool
      position_form == "compact"
    end

    def p2p? : Bool
      !p2p_mode.off?
    end

    # What the screen share counts, for the report.
    def screen_share_unit : String
      "screens"
    end

    def link_plan_for(game_number : Int32) : LinkPlan
      return LinkPlan::Off unless p2p?
      return LinkPlan::RelayOnly if RunSettings.spread_picks?(game_number, relay_only_share)
      p2p_mode.turn? ? LinkPlan::Turn : LinkPlan::Direct
    end

    # Whether guest `guest_index` (0 to `GUEST_COUNT - 1`) of game
    # `game_number` stays relay-fed whatever the game's plan.
    def screen_stays_relay_fed?(game_number : Int32, guest_index : Int32) : Bool
      # The guest order rotates from game to game, so a share such as 1/3
      # lands on each guest in turn, not on the same seat.
      rotated_index = (guest_index + game_number) % GUEST_COUNT
      RunSettings.spread_picks?(game_number * GUEST_COUNT + rotated_index, relay_only_screen_share)
    end

    # The player id of seat *seat_index* (0 the host, then the guests) in
    # game *game_number*: lowercase letters, digits and dashes, as the relay's
    # `SCREEN_ID_PATTERN` asks.
    def self.player_id_for(game_number : Int32, seat_index : Int32) : String
      seat_index.zero? ? "load-#{game_number}-h" : "load-#{game_number}-g#{seat_index}"
    end

    # The world the host of game *game_number* opens its room with.
    def self.world_identifier_for(game_number : Int32) : String
      "load-world-#{game_number}"
    end

    # Spreads a share evenly through a numbered sequence: item n is picked
    # when the running count of picked items steps up at n.
    def self.spread_picks?(number : Int32, share : Float64) : Bool
      ((number + 1) * share).floor > (number * share).floor
    end
  end

  # Guests in one game; with the host that is the four phones a kit room
  # seats by default (`GameLimits#max_players_per_room`).
  GUEST_COUNT = 3

  # `--p2p`: whether guests open direct links, and through what.
  enum P2pMode
    # Every guest on the relay; no signaling.
    Off
    # Links open over the candidates the deployment allows.
    Direct
    # Links open through a TURN server (relay candidates only).
    Turn
  end

  # `--transport`: how a phone's WebSocket reaches the relay.
  enum Transport
    # An HTTP/1.1 Upgrade on a connection of its own (AC5's generator).
    Http1
    # An RFC 8441 extended CONNECT stream of an HTTP/2 connection.
    Http2

    # "h1" or "h2", as `--transport` and the report name it.
    def label : String
      http2? ? "h2" : "h1"
    end

    # The transport *label* ("h1" or "h2") names, or nil.
    def self.from_label?(label : String) : Transport?
      case label
      when "h1" then Http1
      when "h2" then Http2
      end
    end
  end

  # One phone's WebSocket to the relay, over either transport. `run` reads
  # until the socket closes, handing each text message to the block given to
  # `on_message`; any fiber may `send` (sends are serialized).
  abstract class PhoneSocket
    @message_handler : Proc(String, Nil)? = nil

    abstract def transport : Transport
    abstract def send(message : String) : Nil
    abstract def closed? : Bool
    abstract def close : Nil
    abstract def run : Nil

    # Set before `run`.
    def on_message(&handler : String -> Nil) : Nil
      @message_handler = handler
    end

    protected def hand_on(message : String) : Nil
      @message_handler.try &.call(message)
    end
  end

  # A WebSocket on an HTTP/1.1 connection of its own.
  class Http1PhoneSocket < PhoneSocket
    @write_lock = Mutex.new

    def initialize(@socket : HTTP::WebSocket)
      @socket.on_message { |message| hand_on(message) }
      @socket.on_ping { |message| answer_ping(message) }
    end

    def transport : Transport
      Transport::Http1
    end

    def send(message : String) : Nil
      @write_lock.synchronize { @socket.send(message) }
    end

    def closed? : Bool
      @socket.closed?
    end

    def close : Nil
      @write_lock.synchronize { @socket.close }
    end

    def run : Nil
      @socket.run
    end

    private def answer_ping(message : String) : Nil
      @write_lock.synchronize { @socket.pong(message) unless @socket.closed? }
    rescue IO::Error
    end
  end

  # A WebSocket that is one stream of an HTTP/2 connection. When the phone
  # owns its connection (`--phones-per-connection 1`, as a browser tab),
  # closing the socket closes the connection too.
  class Http2PhoneSocket < PhoneSocket
    def initialize(@session : Amber::HTTP2::Client::WebSocketSession, @client : Amber::HTTP2::Client,
                   @owns_whole_connection : Bool)
    end

    def transport : Transport
      Transport::Http2
    end

    def send(message : String) : Nil
      @session.send(message)
    end

    def closed? : Bool
      @session.closed?
    end

    def close : Nil
      @session.close
    ensure
      @client.close if @owns_whole_connection
    end

    # Binary messages are not part of the kit relay's protocol; they are skipped.
    def run : Nil
      while message = @session.receive?
        hand_on(message) if message.is_a?(String)
      end
    end
  end

  # The HTTP/2 connections of one run: phone N uses connection
  # N / `phones_per_connection`, so with 1 each phone has a connection of its
  # own. Each connection is an `Amber::HTTP2::Client`, which opens it on the
  # first WebSocket and again when it was lost.
  class Http2ConnectionPool
    @lock = Mutex.new
    @client_by_connection_number = {} of Int32 => Amber::HTTP2::Client

    def initialize(@settings : RunSettings)
    end

    # True when each phone has a connection of its own.
    def owns_whole_connection? : Bool
      @settings.phones_per_connection == 1
    end

    def client_for(phone_number : Int32) : Amber::HTTP2::Client
      connection_number = phone_number // @settings.phones_per_connection
      @lock.synchronize do
        @client_by_connection_number[connection_number] ||= new_client
      end
    end

    private def new_client : Amber::HTTP2::Client
      uri = URI.parse(@settings.relay_url)
      host = uri.host.presence || "127.0.0.1"
      Amber::HTTP2::Client.new(host, uri.port || 443, RelayLoad.http2_tls_context(@settings.ca_file),
        max_response_body_bytesize: @settings.max_relay_message_bytesize)
    end
  end

  # What one game's guests ended up on, for the per-game traffic counts.
  enum GameShape
    # `--p2p off`.
    Off
    # Every guest's link opens.
    AllChannel
    # Some guests' links open and some stay relay-fed.
    Mixed
    # No guest's link opens.
    RelayOnly
  end

  # How one simulated game's guests reach its host.
  enum LinkPlan
    # No signaling; everything through the relay (`--p2p off`).
    Off
    # Links open over host candidates (and server-reflexive ones with
    # `--turn on`).
    Direct
    # Links open through a TURN server (relay candidates only).
    Turn
    # Signals traded, links never open, so every guest stays on the relay.
    RelayOnly

    def opens_links? : Bool
      direct? || turn?
    end

    def status_word : String
      turn? ? "turn" : "direct"
    end
  end

  # Delivery samples and traffic counts, shared by every socket's fiber.
  class TrafficLog
    @lock = Mutex.new
    @list_of_position_latencies = [] of Float64
    @list_of_world_latencies = [] of Float64
    @messages_received = 0_i64
    @bytes_received = 0_i64
    @messages_sent = 0_i64
    @bytes_sent = 0_i64
    @refused_games = 0
    @rejoins_welcomed = 0
    @rejoins_seat_proven = 0
    @rejoins_turned_away = 0
    # Exceptions from the generator's own code in a phone's read loop (a bug
    # here, not the relay), and the classes already logged.
    @generator_error_count = 0
    @list_of_logged_error_classes = Set(String).new
    @list_of_signal_latencies = [] of Float64
    @list_of_handshake_latencies = [] of Float64
    # Relay messages (both ways) by the shape of the game they belong to.
    @messages_by_shape = Hash(GameShape, Int64).new(0_i64)
    # Positions and worlds that never arrived, by game number.
    @lost_messages_by_game = Hash(Int32, Int64).new(0_i64)
    @out_of_order_message_count = 0_i64
    # Sockets opened since the run began, by the transport each ran over.
    @socket_count_by_transport = Hash(Transport, Int32).new(0)

    # *count* positions or worlds of game *game_number* skipped by one phone.
    def record_lost_messages(game_number : Int32, count : Int64) : Nil
      return unless count.positive?
      @lock.synchronize { @lost_messages_by_game[game_number] += count }
    end

    # A position or world no newer than the last one of its stream.
    def record_out_of_order_message : Nil
      @lock.synchronize { @out_of_order_message_count += 1 }
    end

    def record_received(byte_count : Int32, shape : GameShape) : Nil
      @lock.synchronize do
        @messages_received += 1
        @bytes_received += byte_count
        @messages_by_shape[shape] += 1
      end
    end

    def record_sent(byte_count : Int32, shape : GameShape) : Nil
      @lock.synchronize do
        @messages_sent += 1
        @bytes_sent += byte_count
        @messages_by_shape[shape] += 1
      end
    end

    # One offer, answer or candidate batch, from send to arrival.
    def record_signal_latency(milliseconds : Float64) : Nil
      @lock.synchronize { @list_of_signal_latencies << milliseconds }
    end

    # The host's offer sent to its answer back, through the relay both ways.
    def record_handshake_latency(milliseconds : Float64) : Nil
      @lock.synchronize { @list_of_handshake_latencies << milliseconds }
    end

    def record_position_latency(milliseconds : Float64) : Nil
      @lock.synchronize { @list_of_position_latencies << milliseconds }
    end

    def record_world_latency(milliseconds : Float64) : Nil
      @lock.synchronize { @list_of_world_latencies << milliseconds }
    end

    # A phone's socket opened over *transport* (a rejoin's socket too).
    def record_socket_opened(transport : Transport) : Nil
      @lock.synchronize { @socket_count_by_transport[transport] += 1 }
    end

    # *error* came from the generator's own code, not the relay's socket: it
    # counts in the step's `generator_errors`, and the first of each class is
    # logged with its message.
    def record_generator_error(error : Exception) : Nil
      is_first_of_its_class = @lock.synchronize do
        @generator_error_count += 1
        @list_of_logged_error_classes.add?(error.class.name)
      end
      Log.error(exception: error) { "generator error #{error.class.name}: #{error.message}" } if is_first_of_its_class
    end

    def record_refused_game : Nil
      @lock.synchronize { @refused_games += 1 }
    end

    # A phone that came back after its socket closed: welcomed (and whether
    # the relay took its seat token as proof), or turned away.
    def record_rejoin(is_welcomed : Bool, is_seat_proven : Bool) : Nil
      @lock.synchronize do
        if is_welcomed
          @rejoins_welcomed += 1
          @rejoins_seat_proven += 1 if is_seat_proven
        else
          @rejoins_turned_away += 1
        end
      end
    end

    # Hands back everything counted since the last call and starts again,
    # except the refused games, the rejoins and the generator errors, which
    # count from the start of the run: games are refused while they open, before a step's
    # measurement begins.
    def take_counts : TrafficCounts
      @lock.synchronize do
        counts = TrafficCounts.new(@list_of_position_latencies, @list_of_world_latencies, @list_of_signal_latencies,
          @list_of_handshake_latencies, @messages_received, @bytes_received, @messages_sent, @bytes_sent,
          @refused_games, @messages_by_shape, @rejoins_welcomed, @rejoins_seat_proven, @rejoins_turned_away,
          @lost_messages_by_game, @out_of_order_message_count, @socket_count_by_transport.dup, @generator_error_count)
        @list_of_position_latencies = [] of Float64
        @list_of_world_latencies = [] of Float64
        @list_of_signal_latencies = [] of Float64
        @list_of_handshake_latencies = [] of Float64
        @messages_by_shape = Hash(GameShape, Int64).new(0_i64)
        @lost_messages_by_game = Hash(Int32, Int64).new(0_i64)
        @out_of_order_message_count = 0_i64
        @messages_received = @bytes_received = @messages_sent = @bytes_sent = 0_i64
        counts
      end
    end
  end

  # What TrafficLog counted over one stretch of the run.
  record TrafficCounts,
    list_of_position_latencies : Array(Float64),
    list_of_world_latencies : Array(Float64),
    list_of_signal_latencies : Array(Float64),
    list_of_handshake_latencies : Array(Float64),
    messages_received : Int64,
    bytes_received : Int64,
    messages_sent : Int64,
    bytes_sent : Int64,
    refused_games : Int32,
    messages_by_shape : Hash(GameShape, Int64),
    rejoins_welcomed : Int32,
    rejoins_seat_proven : Int32,
    rejoins_turned_away : Int32,
    lost_messages_by_game : Hash(Int32, Int64),
    out_of_order_message_count : Int64,
    socket_count_by_transport : Hash(Transport, Int32),
    generator_error_count : Int32 do
    # "h2" when every socket opened so far ran over HTTP/2, otherwise "h1"
    # (an asked-for h2 that fell back to HTTP/1.1 reports "h1").
    def negotiated_transport : Transport
      has_only_http2 = socket_count_by_transport[Transport::Http2] > 0 && socket_count_by_transport[Transport::Http1] == 0
      has_only_http2 ? Transport::Http2 : Transport::Http1
    end
  end

  # The data of an offer, answer or candidate batch the generator
  # sends. Sizes follow the browser's: a data-channel offer of about 1.5 to 3
  # KB, an answer a little smaller, candidates of about 200 bytes each.
  module SignalBodies
    FINGERPRINT_BYTES = 32

    def self.offer(policy : String, attempt : Int32) : String
      {attempt: attempt, policy: policy, type: "offer", sdp: description(Random.rand(1500..3000)),
       t: RelayLoad.milliseconds_since_start.round(1)}.to_json
    end

    def self.answer(attempt : Int32) : String
      {attempt: attempt, type: "answer", sdp: description(Random.rand(1200..2000)),
       t: RelayLoad.milliseconds_since_start.round(1)}.to_json
    end

    # The host giving up on an attempt (direct_links.js gaveUpOn).
    def self.closed_offer(attempt : Int32) : String
      {attempt: attempt, closed: true, t: RelayLoad.milliseconds_since_start.round(1)}.to_json
    end

    # One 60 ms batch: `candidate_type` is host, srflx or relay.
    def self.candidates(candidate_type : String, count : Int32, attempt : Int32) : String
      username_fragment = Random::Secure.hex(2)
      list_of_candidates = (1..count).map do |index|
        port = Random.rand(49152..65535)
        line = case candidate_type
               when "host"  then "candidate:#{Random.rand(1_000_000_000)} 1 udp 2122260223 #{Random::Secure.hex(4)}-#{Random::Secure.hex(2)}.local #{port} typ host generation 0 ufrag #{username_fragment} network-id #{index} network-cost 10"
               when "srflx" then "candidate:#{Random.rand(1_000_000_000)} 1 udp 1686052607 203.0.113.#{Random.rand(1..254)} #{port} typ srflx raddr 0.0.0.0 rport 0 generation 0 ufrag #{username_fragment} network-id #{index} network-cost 10"
               else              "candidate:#{Random.rand(1_000_000_000)} 1 udp 41885439 198.51.100.#{Random.rand(1..254)} #{port} typ relay raddr 203.0.113.#{Random.rand(1..254)} rport #{port} generation 0 ufrag #{username_fragment} network-id #{index} network-cost 10"
               end
        {candidate: line, sdpMid: "0", sdpMLineIndex: 0, usernameFragment: username_fragment}
      end
      {attempt: attempt, candidates: list_of_candidates, t: RelayLoad.milliseconds_since_start.round(1)}.to_json
    end

    # A data-channel session description, filled to `target_bytes` with the
    # attribute lines a browser adds (extensions, ICE options, extmap-style
    # padding stands in for the rest).
    private def self.description(target_bytes : Int32) : String
      fingerprint = Random::Secure.random_bytes(FINGERPRINT_BYTES).map { |byte| byte.to_s(16, upcase: true).rjust(2, '0') }.join(':')
      String.build(target_bytes + 64) do |text|
        text << "v=0\r\no=- " << Random.rand(Int64::MAX) << " 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
        text << "a=group:BUNDLE 0\r\na=extmap-allow-mixed\r\na=msid-semantic: WMS\r\n"
        text << "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\n"
        text << "a=ice-ufrag:" << Random::Secure.hex(2) << "\r\na=ice-pwd:" << Random::Secure.hex(12) << "\r\n"
        text << "a=ice-options:trickle\r\na=fingerprint:sha-256 " << fingerprint << "\r\n"
        text << "a=setup:actpass\r\na=mid:0\r\na=sctp-port:5000\r\na=max-message-size:262144\r\n"
        while text.bytesize < target_bytes
          text << "a=x-session-detail:" << Random::Secure.hex(24) << "\r\n"
        end
      end
    end
  end

  # The fields of a relay envelope the generator reads (the kit relay's
  # `AmberGameKit::Relay::Envelope`); fields it has no use for are skipped.
  struct Envelope
    include JSON::Serializable
    getter kind : String
    getter code : String = ""
    # Who sent it: the other end of a signal, or the phone just introduced.
    getter player_id : String = ""
    getter role : String = ""
    getter body : String = ""
    getter reopen_token : String = ""
    getter seat_token : String = ""
    @[JSON::Field(key: "seat_proven")]
    getter? seat_proven : Bool = false
  end

  # An envelope the generator sends; a field left nil stays off the wire.
  struct OutgoingEnvelope
    include JSON::Serializable
    getter kind : String
    getter code : String?
    getter player_id : String?
    getter to_player_id : String?
    getter world_identifier : String?
    getter reopen_token : String?
    getter seat_token : String?
    getter body : String?

    def initialize(@kind, @code = nil, @player_id = nil, @to_player_id = nil, @world_identifier = nil,
                   @reopen_token = nil, @seat_token = nil, @body = nil)
    end
  end

  # The body of a `direct_link_signal` envelope: the step and its data (the
  # offer, answer or candidates as JSON text), as web/kit/direct_links.js
  # sends it.
  struct LinkSignal
    include JSON::Serializable
    getter signal : String
    @[JSON::Field(key: "data")]
    getter signal_data : String = ""

    def initialize(@signal, @signal_data)
    end
  end

  # A keyed position, a world or a signal's data, as far as its send time.
  struct StampedBody
    include JSON::Serializable
    @[JSON::Field(key: "t")]
    getter sent_at_ms : Float64 = -1.0
    # The sender's running count of this kind (`n`), or -1 when it has none.
    @[JSON::Field(key: "n")]
    getter sequence_number : Int64 = -1
  end

  # The last sequence number heard on each stream (one sender's positions,
  # or one game's worlds) by one phone, so a number that skips ahead shows
  # how many messages of that stream never arrived.
  #
  # ```
  # ledger = RelayLoad::StreamGapLedger.new
  # ledger.missing_before("position", "load-0-h", 1) # => 0
  # ledger.missing_before("position", "load-0-h", 4) # => 2
  # ledger.missing_before("position", "load-0-h", 3) # => nil
  # ledger.last_number("position", "load-0-h")       # => 4
  # ```
  #
  # A stream is a kind and its sender: one phone's positions, or a game's
  # worlds (kind "snapshot", sender ""), whichever phone hosts.
  class StreamGapLedger
    @last_number_by_stream = {} of {String, String} => Int64
    @lock = Mutex.new

    # How many messages of the stream were skipped right before *number*:
    # 0 when it follows the last one heard (or is the first heard), nil when
    # it is not newer than the last one (a repeat, or out of order).
    def missing_before(kind : String, sender_id : String, number : Int64) : Int64?
      @lock.synchronize do
        stream = {kind, sender_id}
        last_number = @last_number_by_stream[stream]?
        return nil if last_number && number <= last_number
        @last_number_by_stream[stream] = number
        last_number ? number - last_number - 1 : 0_i64
      end
    end

    # The newest number heard on the stream, or nil when none was.
    def last_number(kind : String, sender_id : String) : Int64?
      @lock.synchronize { @last_number_by_stream[{kind, sender_id}]? }
    end

    # Forgets the stream, so its next number heard is a new baseline.
    def forget(kind : String, sender_id : String) : Nil
      @lock.synchronize { @last_number_by_stream.delete({kind, sender_id}) }
    end
  end

  # The kind of the game's world stream in a `StreamGapLedger`; its sender is "".
  WORLD_STREAM_KIND    = "snapshot"
  POSITION_STREAM_KIND = "position"

  # An offer's link attempt (1, or 2 for the TURN-only retry), and whether
  # it is the host closing that attempt.
  struct OfferAttempt
    include JSON::Serializable
    getter attempt : Int32 = 1
    @[JSON::Field(key: "closed")]
    getter? is_closed : Bool = false
  end

  # One simulated phone: a socket, its read loop, the tokens the relay gave
  # it, and what it sends. A socket that closes while the phone is still in
  # play is replaced, up to `MAX_REJOINS` times, and the phone says hello
  # again with its tokens.
  class SimulatedScreen
    MAX_REJOINS  = 3
    REJOIN_DELAY = 1.second

    getter player_id : String
    getter world_identifier : String
    @socket : PhoneSocket
    @send_lock = Mutex.new
    @welcome = Channel(String).new(1)
    @handler : Proc(Envelope, Float64, Nil)? = nil
    # Set once this phone has reported an open link; from then on its
    # positions travel over the channel, not the relay.
    @is_on_channel = Atomic(Bool).new(false)
    @is_hosting : Atomic(Bool)
    @is_stopped = Atomic(Bool).new(false)
    @is_rejoining = Atomic(Bool).new(false)
    # Set by the first welcome: a socket that closes before it was turned away.
    @was_welcomed = Atomic(Bool).new(false)
    @rejoin_count = Atomic(Int32).new(0)
    @token_lock = Mutex.new
    @code = ""
    @seat_token = ""
    @reopen_token = ""
    # Which positions and worlds this phone has heard, so a skipped one counts as lost.
    @stream_gap_ledger = StreamGapLedger.new
    @positions_sent = Atomic(Int64).new(0_i64)
    @position_lock = Mutex.new

    # *world_body* makes the world a host opens (or reopens) its room with.
    # *phone_number* picks the phone's HTTP/2 connection in *pool*.
    def initialize(@settings : RunSettings, @traffic_log : TrafficLog, @player_id : String, @world_identifier : String,
                   @game_shape : GameShape, is_host : Bool, @world_body : Proc(String), @game_number : Int32,
                   @pool : Http2ConnectionPool, @phone_number : Int32)
      @is_hosting = Atomic(Bool).new(is_host)
      @socket = RelayLoad.open_phone_socket(@settings, @traffic_log, @pool, @phone_number)
      listen_to(@socket)
    end

    def listen : Nil
      spawn { run_until_stopped }
    end

    # Introductions, host changes and signals go to this handler, with the
    # time they arrived. Set it before `listen`.
    def on_relay_event(&handler : Envelope, Float64 -> Nil) : Nil
      @handler = handler
    end

    def on_channel? : Bool
      @is_on_channel.get
    end

    def hosting? : Bool
      @is_hosting.get
    end

    def stopped? : Bool
      @is_stopped.get
    end

    def rejoin_count : Int32
      @rejoin_count.get
    end

    def code : String
      @token_lock.synchronize { @code }
    end

    def seat_token : String
      @token_lock.synchronize { @seat_token }
    end

    def reopen_token : String
      @token_lock.synchronize { @reopen_token }
    end

    # Ends this phone for good: no rejoin follows.
    def stop : Nil
      @is_stopped.set(true)
      @send_lock.synchronize { @socket.close rescue nil }
    end

    # Closes the socket as a dropped network would; the phone rejoins.
    def drop_connection : Nil
      @send_lock.synchronize { @socket.close rescue nil }
    end

    # What a guest does once its link opens: tells the relay its path and
    # how long the link took.
    def report_link_open(path : String, open_ms : Float64) : Nil
      say("rtc_status", body: path)
      say("rtc_open_time", body: {path: path, ms: open_ms.round}.to_json)
      @is_on_channel.set(true)
    end

    # A guest's first hello: the code the host's welcome carried.
    def join(code : String) : Nil
      @token_lock.synchronize { @code = code }
      say_hello
    end

    # `open` for a host (with its code and reopen token once it has them),
    # `join` with the seat token for a guest.
    def say_hello : Nil
      code, seat_token, reopen_token = @token_lock.synchronize { {@code, @seat_token, @reopen_token} }
      envelope = if hosting?
                   OutgoingEnvelope.new("open", code: code.presence, player_id: @player_id, world_identifier: @world_identifier,
                     reopen_token: reopen_token.presence, seat_token: seat_token.presence, body: @world_body.call)
                 else
                   OutgoingEnvelope.new("join", code: code, player_id: @player_id, seat_token: seat_token.presence)
                 end
      send_text(envelope.to_json)
    end

    # Sends one envelope; true when it was written to an open socket.
    def say(kind : String, body : String, to_player_id : String? = nil) : Bool
      send_text(OutgoingEnvelope.new(kind, to_player_id: to_player_id, body: body).to_json)
    end

    # The positions this phone has handed to the relay so far (the number
    # the last one carried).
    def positions_sent : Int64
      @positions_sent.get
    end

    # Hands the relay the next position, numbered one past the last one sent;
    # *body_for* makes the body from that number. The count moves only when
    # the socket took it, so a receiver's gap means the relay lost it.
    def send_next_position(& : Int64 -> String) : Nil
      @position_lock.synchronize do
        number = @positions_sent.get + 1
        @positions_sent.set(number) if say("position", yield number)
      end
    end

    # The newest number this phone heard on a stream (see `StreamGapLedger`).
    def last_heard(kind : String, sender_id : String) : Int64?
      @stream_gap_ledger.last_number(kind, sender_id)
    end

    # One `direct_link_signal`: *signal* is offer, answer or candidate.
    def say_signal(to_player_id : String, signal : String, signal_data : String) : Nil
      say("direct_link_signal", LinkSignal.new(signal, signal_data).to_json, to_player_id)
    end

    # The code the relay gave this phone, or "" when it turned the phone
    # away or did not answer.
    def wait_for_welcome : String
      select
      when code = @welcome.receive
        code
      when timeout(10.seconds)
        ""
      end
    end

    private def open_socket : PhoneSocket
      socket = RelayLoad.open_phone_socket(@settings, @traffic_log, @pool, @phone_number)
      listen_to(socket)
      socket
    end

    private def listen_to(socket : PhoneSocket) : Nil
      socket.on_message { |message| read_message(message) }
    end

    # Runs the socket; when it closes while the phone is in play, opens a
    # new one and says hello again with the tokens it holds.
    private def run_until_stopped : Nil
      loop do
        socket = @send_lock.synchronize { @socket }
        is_phone_lost = false
        begin
          socket.run
        rescue error : IO::Error | RelayLoad::TLSFailure
          is_phone_lost = RelayLoad.loses_the_phone?(error)
        rescue error
          # The generator's own code failed (a message handler, say): a
          # rejoin would blame the relay, so the phone stops and the step
          # counts the error.
          @traffic_log.record_generator_error(error)
          return stop
        end
        # The relay closed the socket before seating the phone (its network
        # holds its share of connections, say): the game is turned away now,
        # not when the welcome wait runs out.
        unless @was_welcomed.get
          hand_welcome_on("")
          return
        end
        return stop if is_phone_lost
        return if stopped? || @rejoin_count.get >= MAX_REJOINS
        sleep REJOIN_DELAY
        return if stopped?
        @rejoin_count.add(1)
        begin
          new_socket = open_socket
        rescue IO::Error | Socket::Error | RelayLoad::TLSFailure
          @traffic_log.record_rejoin(is_welcomed: false, is_seat_proven: false)
          return
        end
        @send_lock.synchronize { @socket = new_socket }
        # The relay feeds a new socket until it reports a link again.
        @is_on_channel.set(false)
        @is_rejoining.set(true)
        say_hello
      end
    end

    private def send_text(message : String) : Bool
      is_sent = send_safely { @socket.send(message) }
      @traffic_log.record_sent(message.bytesize, @game_shape) if is_sent
      is_sent
    end

    # Runs the block under the send lock while the socket is open; true when
    # it ran without an IO error. An error that loses the phone
    # (`RelayLoad.loses_the_phone?`) stops it; a `StreamClosedError` (the
    # reader released the stream first) leaves the rejoin to the read loop.
    private def send_safely(&) : Bool
      @send_lock.synchronize do
        return false if @socket.closed?
        yield
        true
      end
    rescue error : IO::Error
      stop if RelayLoad.loses_the_phone?(error)
      false
    end

    private def read_message(message : String) : Nil
      received_at = RelayLoad.milliseconds_since_start
      @traffic_log.record_received(message.bytesize, @game_shape)
      envelope = Envelope.from_json(message)
      case envelope.kind
      when "welcome"                    then take_welcome(envelope)
      when "role"                       then take_host_role(envelope)
      when "reopen_token"               then keep_reopen_token(envelope.reopen_token)
      when "refused", "full", "no_room" then take_refusal
      when "snapshot"                   then record_world(envelope.body, received_at)
      when "position"                   then record_position(envelope.body, envelope.player_id, received_at)
      when "direct_link_signal"
        record_signal(envelope.body, received_at)
        hand_to_handler(envelope, received_at)
      when "host_changed"
        # The relay feeds every phone again until it reports a link to the
        # new host.
        @is_hosting.set(false)
        @is_on_channel.set(false)
        hand_to_handler(envelope, received_at)
      when "peer_joined"
        hand_to_handler(envelope, received_at)
      end
    rescue JSON::ParseException | JSON::SerializableError
    end

    private def take_welcome(envelope : Envelope) : Nil
      @token_lock.synchronize do
        @code = envelope.code
        @seat_token = envelope.seat_token unless envelope.seat_token.empty?
        @reopen_token = envelope.reopen_token unless envelope.reopen_token.empty?
      end
      @is_hosting.set(envelope.role == "host")
      @was_welcomed.set(true)
      if @is_rejoining.swap(false)
        @traffic_log.record_rejoin(is_welcomed: true, is_seat_proven: envelope.seat_proven?)
      else
        hand_welcome_on(envelope.code)
      end
    end

    # The relay handed this phone the host role: it sends the worlds now.
    private def take_host_role(envelope : Envelope) : Nil
      keep_reopen_token(envelope.reopen_token)
      @is_hosting.set(true)
      @is_on_channel.set(false)
      # A host hears no worlds; should it be a guest again, its first world heard is a new baseline.
      @stream_gap_ledger.forget(WORLD_STREAM_KIND, "")
    end

    private def keep_reopen_token(token : String) : Nil
      return if token.empty?
      @token_lock.synchronize { @reopen_token = token }
    end

    private def take_refusal : Nil
      if @is_rejoining.swap(false)
        @traffic_log.record_rejoin(is_welcomed: false, is_seat_proven: false)
        stop
      else
        hand_welcome_on("")
      end
    end

    # Never blocks: a welcome nobody waits for is dropped.
    private def hand_welcome_on(code : String) : Nil
      select
      when @welcome.send(code)
      else
      end
    end

    private def hand_to_handler(envelope : Envelope, received_at : Float64) : Nil
      handler = @handler
      handler.call(envelope, received_at) if handler
    end

    private def record_signal(body : String, received_at : Float64) : Nil
      stamp = StampedBody.from_json(LinkSignal.from_json(body).signal_data).sent_at_ms
      @traffic_log.record_signal_latency(received_at - stamp) if stamp >= 0
    end

    private def record_world(body : String, received_at : Float64) : Nil
      world = StampedBody.from_json(body)
      stamp = world.sent_at_ms
      @traffic_log.record_world_latency(received_at - stamp) if stamp >= 0
      # One count per game, kept across host changes, so the game is the stream.
      check_sequence(WORLD_STREAM_KIND, "", world.sequence_number)
    end

    # A compact position carries its send time at index 5 and its sequence
    # number at index 6; a keyed one in `t` and `n`.
    private def record_position(body : String, sender_id : String, received_at : Float64) : Nil
      if body.starts_with?('[')
        position = Array(String | Float64 | Int64).from_json(body)
        stamp = position[5]?
        @traffic_log.record_position_latency(received_at - stamp.to_f) if stamp.is_a?(Float64 | Int64)
        sequence_number = position[6]?
        check_sequence(POSITION_STREAM_KIND, sender_id, sequence_number) if sequence_number.is_a?(Int64)
      else
        position = StampedBody.from_json(body)
        stamp = position.sent_at_ms
        @traffic_log.record_position_latency(received_at - stamp) if stamp >= 0
        check_sequence(POSITION_STREAM_KIND, sender_id, position.sequence_number)
      end
    end

    # Counts the positions or worlds of the stream skipped before
    # *sequence_number*, or one out of order; a body with no number (-1) is
    # not counted.
    private def check_sequence(kind : String, sender_id : String, sequence_number : Int64) : Nil
      return if sequence_number < 0
      missing = @stream_gap_ledger.missing_before(kind, sender_id, sequence_number)
      if missing
        @traffic_log.record_lost_messages(@game_number, missing)
      else
        @traffic_log.record_out_of_order_message
      end
    end
  end

  # Opens one game (a host and three guests) and keeps its phones walking
  # and its host sending worlds until the run ends. In p2p modes the host
  # offers each guest a link as the relay introduces it; the guests whose
  # links fail stay relay-fed.
  class SimulateOneGame
    # How long a browser waits for a link before it gives up on the attempt
    # (`CONNECT_TIMEOUT_MS` in web/kit/direct_links.js).
    LINK_TIMEOUT = 4.seconds
    # Candidates leave in batches this far apart (`CANDIDATE_BATCH_MS`).
    CANDIDATE_BATCH = 60.milliseconds

    # Set from the game's own execution context, read by the ramp's.
    @is_running = Atomic(Bool).new(false)
    getter link_plan : LinkPlan
    # How many times `perform` has started: the ramp checks every game ran once.
    @perform_count = Atomic(Int32).new(0)
    getter game_shape : GameShape
    getter world_identifier : String

    # Every phone, host first, once the whole game is seated.
    getter list_of_phones = [] of SimulatedScreen
    # The guests (by player id) whose links never open.
    @list_of_relay_fed_player_ids : Array(String)
    @offer_sent_at_by_player_id = {} of String => Float64
    @offer_lock = Mutex.new
    # Worlds sent to the relay so far, whichever phone hosted them; each
    # world carries its number (`n`) so guests can tell one went missing.
    @world_count = Atomic(Int64).new(0_i64)
    @world_lock = Mutex.new

    # *pool* holds the run's HTTP/2 connections (`--transport h2`); a game
    # run on its own gets a pool of its own.
    def initialize(@settings : RunSettings, @traffic_log : TrafficLog, @game_number : Int32,
                   @pool : Http2ConnectionPool = Http2ConnectionPool.new(settings))
      @link_plan = @settings.link_plan_for(@game_number)
      @world_identifier = RunSettings.world_identifier_for(@game_number)
      list_of_failing_guest_indexes = (0...GUEST_COUNT).to_a.select do |guest_index|
        @link_plan.relay_only? || @settings.screen_stays_relay_fed?(@game_number, guest_index)
      end
      @list_of_relay_fed_player_ids = list_of_failing_guest_indexes.map { |index| RunSettings.player_id_for(@game_number, index + 1) }
      @game_shape =
        if @link_plan.off?
          GameShape::Off
        elsif list_of_failing_guest_indexes.size == GUEST_COUNT
          GameShape::RelayOnly
        elsif list_of_failing_guest_indexes.empty?
          GameShape::AllChannel
        else
          GameShape::Mixed
        end
    end

    # Guests (phones not hosting) that have reported an open link.
    def screens_on_channel : Int32
      list_of_guests.count(&.on_channel?)
    end

    def screen_count : Int32
      list_of_guests.size
    end

    def perform_count : Int32
      @perform_count.get
    end

    def is_running? : Bool
      @is_running.get
    end

    def perform : Nil
      @perform_count.add(1)
      list_of_seated = [] of SimulatedScreen
      host = seat_phone(0, list_of_seated)
      host.say_hello
      code = host.wait_for_welcome
      return turn_game_away(list_of_seated) if code.empty?
      GUEST_COUNT.times do |guest_index|
        guest = seat_phone(guest_index + 1, list_of_seated)
        guest.join(code)
        return turn_game_away(list_of_seated) if guest.wait_for_welcome.empty?
      end
      @list_of_phones = list_of_seated
      @is_running.set(true)
      list_of_seated.each_with_index do |phone, seat_index|
        spawn { walk(phone, seat_index) }
        spawn { send_worlds(phone) }
      end
    rescue ex : IO::Error | Socket::Error | RelayLoad::TLSFailure
      turn_game_away(list_of_seated || [] of SimulatedScreen)
    end

    private def seat_phone(seat_index : Int32, list_of_seated : Array(SimulatedScreen)) : SimulatedScreen
      phone = SimulatedScreen.new(@settings, @traffic_log, RunSettings.player_id_for(@game_number, seat_index),
        @world_identifier, @game_shape, seat_index.zero?, ->opening_world_body, @game_number, @pool,
        @game_number * (GUEST_COUNT + 1) + seat_index)
      list_of_seated << phone
      phone.on_relay_event { |envelope, received_at| react(phone, envelope, received_at) }
      phone.listen
      phone
    end

    private def turn_game_away(list_of_seated : Array(SimulatedScreen)) : Nil
      @traffic_log.record_refused_game
      list_of_seated.each(&.stop)
    end

    private def list_of_guests : Array(SimulatedScreen)
      @list_of_phones.reject(&.hosting?)
    end

    # Whatever phone hosts offers a link to each guest the relay introduces
    # and times each answer; a guest answers each offer from its host.
    private def react(phone : SimulatedScreen, envelope : Envelope, received_at : Float64) : Nil
      return unless @settings.p2p?
      other_id = envelope.player_id
      return if other_id.empty? || other_id == phone.player_id
      case envelope.kind
      when "peer_joined"
        spawn { offer_link(phone, other_id) } if phone.hosting?
      when "direct_link_signal"
        link_signal = LinkSignal.from_json(envelope.body)
        if phone.hosting?
          return unless link_signal.signal == "answer"
          sent_at = @offer_lock.synchronize { @offer_sent_at_by_player_id[other_id]? }
          @traffic_log.record_handshake_latency(received_at - sent_at) if sent_at
        elsif link_signal.signal == "offer"
          offer = OfferAttempt.from_json(link_signal.signal_data)
          return if offer.is_closed?
          spawn { answer_link(phone, other_id, offer.attempt, received_at) }
        end
      end
    rescue JSON::ParseException | JSON::SerializableError
    end

    private def link_opens_for?(player_id : String) : Bool
      !@list_of_relay_fed_player_ids.includes?(player_id)
    end

    # One link from the host's side. A link that does not open is closed
    # after the timeout and, only when the deployment has TURN, retried
    # through TURN once and closed again (direct_links.js gaveUpOn).
    private def offer_link(host : SimulatedScreen, guest_id : String) : Nil
      first_policy = @link_plan.turn? ? "relay" : "all"
      send_offer(host, guest_id, 1, first_policy)
      return if link_opens_for?(guest_id)
      sleep LINK_TIMEOUT
      host.say_signal(guest_id, "offer", SignalBodies.closed_offer(1))
      return unless first_policy == "all" && @settings.has_turn_servers?
      send_offer(host, guest_id, 2, "relay")
      sleep LINK_TIMEOUT
      host.say_signal(guest_id, "offer", SignalBodies.closed_offer(2))
    end

    private def send_offer(host : SimulatedScreen, guest_id : String, attempt : Int32, policy : String) : Nil
      # createOffer and setLocalDescription
      sleep Random.rand(5..15).milliseconds
      @offer_lock.synchronize { @offer_sent_at_by_player_id[guest_id] = RelayLoad.milliseconds_since_start }
      host.say_signal(guest_id, "offer", SignalBodies.offer(policy, attempt))
      send_candidates(host, guest_id, attempt, is_turn_only: policy == "relay")
    end

    private def answer_link(guest : SimulatedScreen, host_id : String, attempt : Int32, offer_received_at : Float64) : Nil
      sleep Random.rand(5..15).milliseconds
      guest.say_signal(host_id, "answer", SignalBodies.answer(attempt))
      is_turn_only = @link_plan.turn? || attempt > 1
      send_candidates(guest, host_id, attempt, is_turn_only)
      # A link that never opens never reports: the relay keeps feeding it.
      return unless link_opens_for?(guest.player_id)
      # ICE checks, DTLS and SCTP before both channels open.
      sleep (is_turn_only ? Random.rand(300..800) : Random.rand(150..400)).milliseconds
      guest.report_link_open(@link_plan.status_word, RelayLoad.milliseconds_since_start - offer_received_at)
    end

    # Host (mDNS) candidates, then a server-reflexive one once STUN answers
    # when the deployment has STUN; a TURN-only attempt gathers one relay
    # candidate after its allocation.
    private def send_candidates(phone : SimulatedScreen, to_id : String, attempt : Int32, is_turn_only : Bool) : Nil
      if is_turn_only
        sleep CANDIDATE_BATCH + Random.rand(0..240).milliseconds
        phone.say_signal(to_id, "candidate", SignalBodies.candidates("relay", 1, attempt))
      else
        sleep CANDIDATE_BATCH
        phone.say_signal(to_id, "candidate", SignalBodies.candidates("host", 2, attempt))
        return unless @settings.has_turn_servers?
        sleep CANDIDATE_BATCH + Random.rand(0..60).milliseconds
        phone.say_signal(to_id, "candidate", SignalBodies.candidates("srflx", 1, attempt))
      end
    end

    # Whether any guest still depends on the relay.
    private def has_relay_fed_guests? : Bool
      list_of_guests.any? { |guest| !guest.on_channel? }
    end

    # The relay hears a guest's position only while the relay feeds it, and
    # the host's own only while some guest is still relay-fed.
    private def relay_needs_position_from?(phone : SimulatedScreen) : Bool
      phone.hosting? ? has_relay_fed_guests? : !phone.on_channel?
    end

    private def walk(phone : SimulatedScreen, seat : Int32) : Nil
      every = (1.0 / @settings.positions_per_second).seconds
      sleep (every.total_seconds * Random.rand).seconds
      step = 0
      until phone.stopped?
        step += 1
        if relay_needs_position_from?(phone)
          walk_x = (40.0 + (step % 120) * 1.2 + seat * 8).round(1)
          walk_y = (60.0 + seat * 10).round(1)
          # Each position carries the phone's count of positions the relay
          # took, so a receiver that sees a number skip knows one was lost.
          phone.send_next_position do |sequence_number|
            stamp = RelayLoad.milliseconds_since_start.round(1)
            if @settings.compact?
              {@settings.place_name, walk_x, walk_y, "r", 1, stamp, sequence_number}.to_json
            else
              {place: @settings.place_name, x: walk_x, y: walk_y, facing: "right", moving: true, t: stamp, n: sequence_number}.to_json
            end
          end
        end
        sleep every
      end
    end

    # Whichever phone hosts sends every snapshot to the relay, links or not:
    # the relay keeps the latest world for handoff and reconnects. The rate
    # depends on whether every guest is on a channel right now.
    private def send_worlds(phone : SimulatedScreen) : Nil
      until phone.stopped?
        rate = has_relay_fed_guests? ? @settings.snapshots_per_second : @settings.snapshots_per_second_all_channel
        sleep (1.0 / rate).seconds
        send_next_world(phone) if phone.hosting?
      end
    end

    # Hands the relay the game's next world, numbered one past the last one
    # the relay took; the count moves only when the socket took it.
    private def send_next_world(phone : SimulatedScreen) : Nil
      @world_lock.synchronize do
        number = @world_count.get + 1
        @world_count.set(number) if phone.say("snapshot", world_body(number))
      end
    end

    # The newest position number each phone has handed the relay, and the
    # game's newest world number: what every other phone should have heard
    # once the relay has passed them on.
    def list_of_sent_marks : Array({String, String, Int64})
      list_of_marks = @list_of_phones.map { |phone| {POSITION_STREAM_KIND, phone.player_id, phone.positions_sent} }
      list_of_marks << {WORLD_STREAM_KIND, "", @world_count.get}
      list_of_marks
    end

    # How many deliveries of the marked messages never arrived: for every
    # phone still seated, the shortfall between each mark and the newest
    # number that phone heard on that stream (a phone hears neither its own
    # positions nor, while hosting, the worlds). Catches what a gap cannot:
    # a stream that stalls and the messages after the last one heard.
    def count_undelivered(list_of_marks : Array({String, String, Int64})) : Int64
      @list_of_phones.sum(0_i64) do |receiver|
        next 0_i64 if receiver.stopped?
        list_of_marks.sum(0_i64) do |(kind, sender_id, sent)|
          next 0_i64 if kind == POSITION_STREAM_KIND && sender_id == receiver.player_id
          next 0_i64 if kind == WORLD_STREAM_KIND && receiver.hosting?
          next 0_i64 if sent.zero?
          heard = receiver.last_heard(kind, sender_id) || 0_i64
          heard < sent ? sent - heard : 0_i64
        end
      end
    end

    # Phones of a running game that have stopped for good (turned away on a
    # rejoin, or out of rejoins).
    def count_phones_gone : Int32
      @list_of_phones.count(&.stopped?)
    end

    # The world a host opens or reopens its room with: the last number sent,
    # since the relay keeps it rather than passing it on as a new snapshot.
    private def opening_world_body : String
      world_body(@world_count.get)
    end

    private def world_body(sequence_number : Int64) : String
      {t: RelayLoad.milliseconds_since_start.round(1), n: sequence_number, pad: "w" * @settings.world_bytes}.to_json
    end
  end

  # How much CPU time and memory a process has used, from `ps`.
  struct ProcessUsage
    getter cpu_seconds : Float64
    getter resident_kib : Int64

    def initialize(@cpu_seconds, @resident_kib)
    end

    def self.read(pid : Int64) : ProcessUsage
      return new(0.0, 0_i64) if pid <= 0
      output = IO::Memory.new
      Process.run("ps", ["-o", "time=,rss=", "-p", pid.to_s], output: output)
      columns = output.to_s.split
      return new(0.0, 0_i64) if columns.size < 2
      new(cpu_seconds_from(columns[0]), columns[1].to_i64)
    end

    # ps prints CPU time as [[D-]HH:]MM:SS.ss.
    def self.cpu_seconds_from(text : String) : Float64
      days = 0.0
      clock = text
      if text.includes?('-')
        day_text, clock = text.split('-', 2)
        days = day_text.to_f
      end
      clock.split(':').reduce(days * 24) { |total, part| total * 60 + part.to_f }
    end
  end

  # The generator self-check for one step: every requested game started
  # exactly once. A game the relay refused still counts, since its `perform`
  # started; a lost game or one started twice means the step measured other
  # games than it reports.
  #
  # ```
  # RelayLoad::CheckThatEveryGameRanOnce.new(10, 10, 10).perform # => nil
  # RelayLoad::CheckThatEveryGameRanOnce.new(9, 10, 10).perform  # => "9 distinct games performed (10 performs) for 10 requested"
  # ```
  struct CheckThatEveryGameRanOnce
    def initialize(@games_performed_distinct : Int32, @game_performs : Int32, @games_requested : Int32)
    end

    # The reason the step fails the check, or nil when it passes.
    def perform : String?
      return if @games_performed_distinct == @games_requested && @game_performs == @games_requested
      "#{@games_performed_distinct} distinct games performed (#{@game_performs} performs) for #{@games_requested} requested"
    end
  end

  # Adds games step by step and reports each step until the relay strains.
  class RampGamesUntilTheRelayStrains
    # Every game opened so far, in order.
    getter list_of_games = [] of SimulateOneGame
    # The execution contexts games are started in, one a worker.
    getter list_of_contexts = [] of Fiber::ExecutionContext::Concurrent

    def initialize(@settings : RunSettings)
      @traffic_log = TrafficLog.new
      @pool = Http2ConnectionPool.new(@settings)
      @settings.worker_count.times do |worker|
        @list_of_contexts << Fiber::ExecutionContext::Concurrent.new("games-#{worker}")
      end
    end

    def perform : Nil
      report = @settings.report_path.empty? ? nil : File.open(@settings.report_path, "a")
      header = {form: @settings.position_form, url: @settings.relay_url, positions_per_second: @settings.positions_per_second,
                snapshots_per_second: @settings.snapshots_per_second, allowance_ms: @settings.position_allowance_ms,
                snapshots_per_second_all_channel: @settings.snapshots_per_second_all_channel,
                snapshot_rates_source: @settings.snapshot_rates_source, p2p: @settings.p2p_mode.to_s.downcase,
                turn: @settings.has_turn_servers? ? "on" : "off", relay_only_game_share: @settings.relay_only_share,
                relay_only_screen_share: @settings.relay_only_screen_share,
                relay_only_screen_share_counts: @settings.screen_share_unit,
                game_offset: @settings.game_offset, workers: @settings.worker_count,
                tcp_nodelay: @settings.tcp_nodelay? ? "on" : "off", requested_transport: @settings.transport.label,
                phones_per_connection: @settings.phones_per_connection, world_bytes: @settings.world_bytes,
                step_seconds: @settings.step_seconds, warmup_seconds: @settings.warmup_seconds,
                latency_limit_ms: @settings.latency_limit_ms, delivery_p99_limit_ms: @settings.delivery_p99_limit_ms,
                strain_on_loss: @settings.strains_on_message_loss?, drain_seconds: @settings.drain_seconds}.to_json
      write_line(report, header)
      last_healthy_step = 0
      @settings.list_of_game_steps.each do |target|
        # A step that adds no games (a hold) goes straight on, so it is
        # measured end to end; one that opens games lets them settle first.
        sleep @settings.warmup_seconds.seconds if open_games_until(target) > 0
        line = measure_step(target)
        write_line(report, line.to_json)
        if reason = self_check_failure(line, target)
          write_line(report, {verdict: "generator_self_check_failed", reason: reason, games_supported: last_healthy_step, strained_at: target}.to_json)
          @did_fail_self_check = true
          break
        end
        if reason = strain_reason(line)
          write_line(report, {verdict: "strained", reason: reason, games_supported: last_healthy_step, strained_at: target}.to_json)
          break
        end
        last_healthy_step = target
      end
      report.try(&.close)
    end

    # True once a step found games performed other than the ones requested.
    getter? did_fail_self_check : Bool = false

    # Why this step does not measure the games it asked for, or nil when
    # every requested game was started exactly once (see `start_game`).
    private def self_check_failure(line : Hash(String, Float64 | Int32 | String), target : Int32) : String?
      distinct = line["games_performed_distinct"].as?(Int32) || 0
      performs = line["game_performs"].as?(Int32) || 0
      CheckThatEveryGameRanOnce.new(distinct, performs, target).perform
    end

    private def write_line(report : File?, line : String) : Nil
      if @settings.is_echoing_report_lines?
        STDOUT.puts(line)
        STDOUT.flush
      end
      return unless report
      report.puts(line)
      report.flush
    end

    # Opens games until *target* are open, each started once in the next
    # worker's context.
    # Returns how many games it opened.
    def open_games_until(target : Int32) : Int32
      opened = 0
      while @list_of_games.size < target
        game = SimulateOneGame.new(@settings, @traffic_log, @settings.game_offset + @list_of_games.size, @pool)
        @list_of_games << game
        start_game(@list_of_contexts[@list_of_games.size % @list_of_contexts.size], game)
        opened += 1
        sleep 15.milliseconds
      end
      opened
    end

    # Starts *game* in *context*. A method of its own, so the fiber captures
    # this game: a block spawned inside the `while` loop above would share
    # the loop's `game` variable, and a fiber that starts late (the context
    # busy with TLS handshakes) would perform a later game again, leaving
    # this one never started.
    private def start_game(context : Fiber::ExecutionContext::Concurrent, game : SimulateOneGame) : Nil
      context.spawn { game.perform }
    end

    private def measure_step(target : Int32) : Hash(String, Float64 | Int32 | String)
      # Introductions happen while games open, before the measured stretch,
      # so their latencies are kept from the opening counts.
      opening = @traffic_log.take_counts
      relay_before = ProcessUsage.read(@settings.relay_pid)
      caddy_before = ProcessUsage.read(@settings.caddy_pid)
      generator_before = ProcessUsage.read(Process.pid.to_i64)
      started = Time.instant
      measured_from = Time.utc
      sleep @settings.step_seconds.seconds
      elapsed = (Time.instant - started).total_seconds
      counts = @traffic_log.take_counts
      measured_to = Time.utc
      messages_undelivered = count_undelivered_after_drain
      # A message lost while games opened or during the warmup is still lost:
      # the step's loss counts cover everything since the last step.
      lost_messages_by_game = counts.lost_messages_by_game.merge(opening.lost_messages_by_game) { |_, measured, opened| measured + opened }
      list_of_delivery_latencies = counts.list_of_position_latencies + counts.list_of_world_latencies
      list_of_signal_latencies = opening.list_of_signal_latencies + counts.list_of_signal_latencies
      list_of_handshake_latencies = opening.list_of_handshake_latencies + counts.list_of_handshake_latencies
      relay_after = ProcessUsage.read(@settings.relay_pid)
      caddy_after = ProcessUsage.read(@settings.caddy_pid)
      generator_after = ProcessUsage.read(Process.pid.to_i64)
      line = {
        "games"         => target,
        "games_running" => @list_of_games.count(&.is_running?),
        "games_refused" => counts.refused_games,
        # Self-check: games whose `perform` started, and how many starts in
        # all. Both equal `games` when the generator kept up.
        "games_performed_distinct" => @list_of_games.count { |game| game.perform_count > 0 },
        "game_performs"            => @list_of_games.sum(&.perform_count),
        "form"                     => @settings.position_form,
        # The transport every socket so far negotiated (see `TrafficCounts#negotiated_transport`).
        "transport"                => counts.negotiated_transport.label,
        "sockets_over_h1"          => counts.socket_count_by_transport[Transport::Http1],
        "sockets_over_h2"          => counts.socket_count_by_transport[Transport::Http2],
        "p2p"                      => @settings.p2p_mode.to_s.downcase,
        "relay_out_messages_per_s" => (counts.messages_received / elapsed).round(1),
        "relay_out_kib_per_s"      => (counts.bytes_received / elapsed / 1024).round(1),
        "relay_in_messages_per_s"  => (counts.messages_sent / elapsed).round(1),
        "relay_in_kib_per_s"       => (counts.bytes_sent / elapsed / 1024).round(1),
        "position_p50_ms"          => percentile(counts.list_of_position_latencies, 0.50),
        "position_p95_ms"          => percentile(counts.list_of_position_latencies, 0.95),
        "position_p99_ms"          => percentile(counts.list_of_position_latencies, 0.99),
        "position_samples"         => counts.list_of_position_latencies.size,
        # Only relay-fed screens get worlds from the relay.
        "world_p50_ms"  => percentile(counts.list_of_world_latencies, 0.50),
        "world_p95_ms"  => percentile(counts.list_of_world_latencies, 0.95),
        "world_p99_ms"  => percentile(counts.list_of_world_latencies, 0.99),
        "world_samples" => counts.list_of_world_latencies.size,
        # Positions and worlds together, each from its send to its arrival.
        "delivery_p50_ms"  => percentile(list_of_delivery_latencies, 0.50),
        "delivery_p99_ms"  => percentile(list_of_delivery_latencies, 0.99),
        "delivery_max_ms"  => (list_of_delivery_latencies.max? || 0.0).round(1),
        "delivery_samples" => list_of_delivery_latencies.size,
        # Positions and worlds a phone never heard (its stream's number
        # skipped them), since the last step's measurement ended, and the
        # games they belong to.
        "messages_lost"            => lost_messages_by_game.values.sum.to_i32,
        "games_with_lost_messages" => lost_messages_by_game.size,
        "messages_out_of_order"    => (counts.out_of_order_message_count + opening.out_of_order_message_count).to_i32,
        # Deliveries still missing `drain_seconds` after the step ended: for
        # every seated phone, each other phone's newest position and the
        # game's newest world it has not heard (-1 with direct links, whose
        # traffic the relay does not carry).
        "messages_undelivered" => messages_undelivered.to_i32,
        # Phones of running games that stopped for good since the run began.
        "phones_gone" => @list_of_games.select(&.is_running?).sum(&.count_phones_gone),
        # Exceptions from the generator's own code since the run began (a
        # bug in this tool, logged once per class); any one ends the ramp.
        "generator_errors" => counts.generator_error_count,
        # The measured stretch on the wall clock, so a sampler on the relay's
        # machine can be read over the same seconds.
        "measured_from_unix_s" => measured_from.to_unix_ms / 1000.0,
        "measured_to_unix_s"   => measured_to.to_unix_ms / 1000.0,
        "signal_p95_ms"        => percentile(list_of_signal_latencies, 0.95),
        "signal_samples"       => list_of_signal_latencies.size,
        "handshake_p95_ms"     => percentile(list_of_handshake_latencies, 0.95),
        "handshake_samples"    => list_of_handshake_latencies.size,
        "screens"              => @list_of_games.sum(&.screen_count),
        "screens_on_channel"   => @list_of_games.sum(&.screens_on_channel),
        # Phones that came back after their socket closed, since the run
        # began: welcomed (and of those, the relay took the seat token as
        # proof), or turned away.
        "rejoins_welcomed"    => counts.rejoins_welcomed,
        "rejoins_seat_proven" => counts.rejoins_seat_proven,
        "rejoins_turned_away" => counts.rejoins_turned_away,
        "relay_cpu_percent"   => ((relay_after.cpu_seconds - relay_before.cpu_seconds) / elapsed * 100).round(1),
        "relay_rss_mib"       => (relay_after.resident_kib / 1024.0).round(1),
        "caddy_cpu_percent"   => ((caddy_after.cpu_seconds - caddy_before.cpu_seconds) / elapsed * 100).round(1),
        "caddy_rss_mib"       => (caddy_after.resident_kib / 1024.0).round(1),
        # The generator's own CPU (all its threads): past a few cores it, not the
        # relay, is what delays deliveries.
        "generator_cpu_percent" => ((generator_after.cpu_seconds - generator_before.cpu_seconds) / elapsed * 100).round(1),
        "combined_cpu_percent"  => ((relay_after.cpu_seconds - relay_before.cpu_seconds +
                                    caddy_after.cpu_seconds - caddy_before.cpu_seconds) / elapsed * 100).round(1),
      } of String => Float64 | Int32 | String
      add_rates_by_shape(line, counts, elapsed)
      line
    end

    # Relay messages (in plus out) a second for one running game of each
    # shape: all screens on channels, mixed, relay-only, or p2p off.
    private def add_rates_by_shape(line : Hash(String, Float64 | Int32 | String), counts : TrafficCounts, elapsed : Float64) : Nil
      GameShape.each do |shape|
        running = @list_of_games.count { |game| game.is_running? && game.game_shape == shape }
        next if running.zero?
        name = shape.to_s.underscore
        line["games_running_#{name}"] = running
        line["relay_messages_per_game_s_#{name}"] = (counts.messages_by_shape[shape] / elapsed / running).round(2)
      end
    end

    # Marks every running game's newest sent numbers, waits `drain_seconds`
    # for the relay to pass them on, and counts the deliveries still missing.
    private def count_undelivered_after_drain : Int64
      return -1_i64 if @settings.p2p?
      list_of_running = @list_of_games.select(&.is_running?)
      list_of_marked = list_of_running.map { |game| {game, game.list_of_sent_marks} }
      sleep @settings.drain_seconds.seconds
      list_of_marked.sum(0_i64) { |(game, list_of_marks)| game.count_undelivered(list_of_marks) }
    end

    # Why the ramp stops here, or nil to go on: an error in the generator's
    # own code (the step does not measure the relay), the CPU target, the
    # generator itself near the threads it may use, a latency past its
    # limit, or (with `strains_on_message_loss`) a message lost or undelivered,
    # a phone gone, or no deliveries at all.
    private def strain_reason(line : Hash(String, Float64 | Int32 | String)) : String?
      position_p95 = line["position_p95_ms"].as?(Float64) || 0.0
      world_p95 = line["world_p95_ms"].as?(Float64) || 0.0
      cpu = line["combined_cpu_percent"].as?(Float64) || 0.0
      generator_cpu = line["generator_cpu_percent"].as?(Float64) || 0.0
      generator_errors = line["generator_errors"].as?(Int32) || 0
      return "generator_error" if generator_errors > 0
      return "cpu_target" if cpu >= @settings.cpu_limit_percent
      return "generator_cpu" if generator_cpu >= @settings.generator_cpu_limit_percent
      return "position_latency" if position_p95 > @settings.latency_limit_ms + @settings.position_allowance_ms
      return "world_latency" if world_p95 > @settings.latency_limit_ms
      delivery_p99 = line["delivery_p99_ms"].as?(Float64) || 0.0
      return "delivery_p99" if @settings.delivery_p99_limit_ms > 0 && delivery_p99 > @settings.delivery_p99_limit_ms
      messages_lost = line["messages_lost"].as?(Int32) || 0
      return "message_loss" if @settings.strains_on_message_loss? && messages_lost > 0
      messages_undelivered = line["messages_undelivered"].as?(Int32) || 0
      return "message_undelivered" if @settings.strains_on_message_loss? && messages_undelivered > 0
      phones_gone = line["phones_gone"].as?(Int32) || 0
      return "phone_gone" if @settings.strains_on_message_loss? && phones_gone > 0
      delivery_samples = line["delivery_samples"].as?(Int32) || 0
      return "no_deliveries" if @settings.strains_on_message_loss? && delivery_samples.zero?
    end

    private def percentile(list_of_values : Array(Float64), fraction : Float64) : Float64
      return 0.0 if list_of_values.empty?
      sorted = list_of_values.sort
      sorted[((sorted.size - 1) * fraction).round.to_i].round(1)
    end
  end
end

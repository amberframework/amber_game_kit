# Opens simulated co-op games against a running relay and adds more until the
# relay strains: p95 delivery latency past its limit, or the relay (plus Caddy
# when there is one) using 80% of one core. Each game is a host phone, three
# guest phones and one TV, speaking the relay's real protocol (start, join, watch, me, snapshot).
#
#   crystal-alpha build --release -Dpreview_mt -Dexecution_context lib/amber_game_kit/tooling/relay_load/relay_load_main.cr -o build/relay_load
#   build/relay_load --url ws://127.0.0.1:3917/my_game/ws --relay-pid 1234 --form legacy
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
# `--p2p direct` (or `turn`) plays phones whose direct links open: the host
# offers each screen a link when the relay introduces it (`peer_joined`,
# `watcher_joined`), both ends trade an answer and candidate batches through
# the relay, the screen reports `rtc_status`, and from then on positions go
# over the (simulated) channel instead of the relay. World snapshots still go
# to the relay, paced by channel state (see Snapshots below), as `web/js/main.js`
# on gr1/snapshot-rate does.
#
# Failed links, as web/js/direct_links.js plays them:
# - `--relay-only-screen-share F` counts screens: each guest or TV stays
#   relay-fed with probability F (spread evenly through the ramp).
#   `--relay-only-tv` puts every failure on the TVs (the share then counts
#   TVs), and a failing TV declines the offer, as a screen that does not want
#   a link does (direct_links.js receiveOffer).
# - `--relay-only-share F` counts games: no screen in the game opens a link.
# A failing guest trades the offer, answer and candidates; after 4 s the host
# sends a closed offer and, only with `--turn on`, retries through TURN once.
# While any screen in a game is relay-fed the host sends its own `me` and,
# every 100 ms, a `relayed_me` with the positions its channel guests sent
# since the last one (main.js `fanOutPositions`).
#
# `--turn off` (the production setting: no STUN or TURN server) means host
# (mDNS) candidates only and no TURN retry.
#
# Snapshots: `--snapshots-per-second` while any screen in the game is
# relay-fed, `--snapshots-per-second-all-channel` while every screen is on a
# channel. This is the pacing of the gr1/snapshot-rate client (a backup
# snapshot at most once a second while every screen is on a channel, planter
# growth in 24ths); the main.js before that branch sends every change.
require "http/web_socket"
require "json"

module RelayLoad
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

  def self.milliseconds_since_start : Float64
    (Time.instant - START).total_milliseconds
  end

  DEFAULT_SNAPSHOTS_PER_SECOND             = 2.61
  DEFAULT_SNAPSHOTS_PER_SECOND_ALL_CHANNEL = 0.86
  DEFAULT_SNAPSHOT_RATES_SOURCE            = "defaults: rates.md, gr1/snapshot-rate client (planter growth in 24ths, commit 07c064b), active play"

  # What one run is asked to do.
  class RunSettings
    property relay_url : String = "ws://127.0.0.1:3917/my_game/ws"
    # The place every simulated phone walks in (the game's own place name).
    property place_name : String = "start"
    property relay_pid : Int64 = 0
    property caddy_pid : Int64 = 0
    # CA certificates that vouch for a wss:// relay; "" uses the system roots.
    property ca_file : String = ""
    # Whether each generator socket sets TCP_NODELAY, as browsers do on
    # their WebSockets (`--tcp-nodelay on`, the default).
    property? tcp_nodelay : Bool = true
    # legacy: keyed JSON `me` at 12.5 a second, one `peer` per position.
    # compact: array `me` at 6 a second, combined `peers` per tick.
    property position_form : String = "legacy"
    property positions_per_second : Float64 = 12.5
    # The host's world rate to the relay while any screen in its game is
    # relay-fed, and while every screen is on a channel: active play as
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
    # The relay plus Caddy (when there is one), as a share of one core.
    property cpu_limit_percent : Float64 = 80.0
    # The generator's own CPU (all threads) past which it, not the relay, is
    # the limit: 90% of its worker threads.
    property generator_cpu_limit_percent : Float64 = 540.0
    property list_of_game_steps : Array(Int32) = [5, 10, 20, 40, 60, 80, 100, 120, 160, 200, 240, 300, 360, 420, 500]
    property worker_count : Int32 = 6
    property report_path : String = ""
    # off: every screen on the relay (no signaling). direct or turn: links
    # open and the screens report that path in `rtc_status`.
    property p2p_mode : P2pMode = P2pMode::Off
    # Whether the deployment hands out STUN and TURN servers (production:
    # none). Without them links gather host candidates only and a failed link
    # gets no TURN retry.
    property? has_turn_servers : Bool = false
    # The share of games, in p2p modes, in which no link opens.
    property relay_only_share : Float64 = 0.0
    # The share of screens (guests and TVs), in p2p modes, whose link never
    # opens; with `is_tv_the_failing_screen?`, the share of TVs.
    property relay_only_screen_share : Float64 = 0.0
    property? is_tv_the_failing_screen : Bool = false
    # Added to every game number, so several generator processes against one
    # relay use distinct player ids.
    property game_offset : Int32 = 0

    def compact? : Bool
      position_form == "compact"
    end

    def p2p? : Bool
      !p2p_mode.off?
    end

    # What the screen share counts, for the report.
    def screen_share_unit : String
      is_tv_the_failing_screen? ? "tvs" : "screens"
    end

    def link_plan_for(game_number : Int32) : LinkPlan
      return LinkPlan::Off unless p2p?
      return LinkPlan::RelayOnly if RunSettings.spread_picks?(game_number, relay_only_share)
      p2p_mode.turn? ? LinkPlan::Turn : LinkPlan::Direct
    end

    # Whether screen `screen_index` (0-2 the guests, `TV_INDEX` the TV) of
    # game `game_number` stays relay-fed whatever the game's plan.
    def screen_stays_relay_fed?(game_number : Int32, screen_index : Int32) : Bool
      if is_tv_the_failing_screen?
        screen_index == TV_INDEX && RunSettings.spread_picks?(game_number, relay_only_screen_share)
      else
        # The screen order rotates from game to game, so a share such as 1/4
        # lands on each guest and the TV in turn, not on the same seat.
        rotated_index = (screen_index + game_number) % SCREENS_PER_GAME
        RunSettings.spread_picks?(game_number * SCREENS_PER_GAME + rotated_index, relay_only_screen_share)
      end
    end

    # Spreads a share evenly through a numbered sequence: item n is picked
    # when the running count of picked items steps up at n.
    def self.spread_picks?(number : Int32, share : Float64) : Bool
      ((number + 1) * share).floor > (number * share).floor
    end
  end

  GUEST_COUNT      = 3
  TV_INDEX         = GUEST_COUNT
  SCREENS_PER_GAME = GUEST_COUNT + 1

  # `--p2p`: whether screens open direct links, and through what.
  enum P2pMode
    # Every screen on the relay; no signaling.
    Off
    # Links open over the candidates the deployment allows.
    Direct
    # Links open through a TURN server (relay candidates only).
    Turn
  end

  # What one game's screens ended up on, for the per-game traffic counts.
  enum GameShape
    # `--p2p off`.
    Off
    # Every screen's link opens.
    AllChannel
    # Some screens' links open and some stay relay-fed.
    Mixed
    # No screen's link opens.
    RelayOnly
  end

  # How one simulated game's screens reach its host.
  enum LinkPlan
    # No signaling; everything through the relay (`--p2p off`).
    Off
    # Links open over host candidates (and server-reflexive ones with
    # `--turn on`).
    Direct
    # Links open through a TURN server (relay candidates only).
    Turn
    # Signals traded, links never open, so every screen stays on the relay.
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
    @list_of_signal_latencies = [] of Float64
    @list_of_handshake_latencies = [] of Float64
    # Relay messages (both ways) by the shape of the game they belong to.
    @messages_by_shape = Hash(GameShape, Int64).new(0_i64)
    @relayed_position_messages = 0_i64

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

    # One `relayed_me` from a host (already counted as sent).
    def record_relayed_positions : Nil
      @lock.synchronize { @relayed_position_messages += 1 }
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

    def record_refused_game : Nil
      @lock.synchronize { @refused_games += 1 }
    end

    # Hands back everything counted since the last call and starts again,
    # except the refused games, which count from the start of the run: games
    # are refused while they open, before a step's measurement begins.
    def take_counts : TrafficCounts
      @lock.synchronize do
        counts = TrafficCounts.new(@list_of_position_latencies, @list_of_world_latencies, @list_of_signal_latencies,
          @list_of_handshake_latencies, @messages_received, @bytes_received, @messages_sent, @bytes_sent,
          @refused_games, @messages_by_shape, @relayed_position_messages)
        @list_of_position_latencies = [] of Float64
        @list_of_world_latencies = [] of Float64
        @list_of_signal_latencies = [] of Float64
        @list_of_handshake_latencies = [] of Float64
        @messages_by_shape = Hash(GameShape, Int64).new(0_i64)
        @relayed_position_messages = 0_i64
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
    relayed_position_messages : Int64

  # The body fields of an offer, answer or candidate batch the generator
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

    # A screen that does not want a link (direct_links.js receiveOffer).
    def self.declined_answer(attempt : Int32) : String
      {attempt: attempt, declined: true, t: RelayLoad.milliseconds_since_start.round(1)}.to_json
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

  # The fields of a relay envelope the generator reads.
  struct Envelope
    include JSON::Serializable
    getter kind : String
    getter code : String = ""
    # Who sent it: the other end of a signal, or the screen just introduced.
    getter player_id : String = ""
    getter body : String = ""
  end

  # A keyed position, a world or a signal, as far as its send time.
  struct StampedBody
    include JSON::Serializable
    @[JSON::Field(key: "t")]
    getter sent_at_ms : Float64 = -1.0
  end

  # An offer's link attempt (1, or 2 for the TURN-only retry), and whether
  # it is the host closing that attempt.
  struct OfferAttempt
    include JSON::Serializable
    getter attempt : Int32 = 1
    @[JSON::Field(key: "closed")]
    getter? is_closed : Bool = false
  end

  # One simulated phone or TV: a socket, its read loop, and what it sends.
  class SimulatedScreen
    getter socket : HTTP::WebSocket
    getter player_id : String
    @send_lock = Mutex.new
    @welcome = Channel(String).new(1)
    @signal_handler : Proc(Envelope, Float64, Nil)? = nil
    # Set once this screen has reported an open link; from then on its
    # positions travel over the channel, not the relay.
    @is_on_channel = Atomic(Bool).new(false)

    def initialize(@settings : RunSettings, @traffic_log : TrafficLog, @player_id : String, @game_shape : GameShape)
      uri = URI.parse(@settings.relay_url)
      @socket = RelayLoad.open_websocket(uri, @settings.ca_file, @settings.tcp_nodelay?)
      @socket.on_message { |message| read_message(message) }
      @socket.on_ping { |message| send_safely { @socket.pong(message) } }
    end

    def listen : Nil
      spawn { @socket.run rescue nil }
    end

    # Signals and introductions (`peer_joined`, `watcher_joined`) go to this
    # handler, with the time they arrived. Set it before `listen`.
    def on_signal(&handler : Envelope, Float64 -> Nil) : Nil
      @signal_handler = handler
    end

    def on_channel? : Bool
      @is_on_channel.get
    end

    # What a guest or TV does once its link opens: tells the relay its path.
    def report_link_open(path : String) : Nil
      say("rtc_status", body: path)
      @is_on_channel.set(true)
    end

    def say(kind : String, code : String = "", body : String = "", to_player_id : String = "") : Nil
      message = if to_player_id.empty?
                  {kind: kind, code: code, player_id: @player_id, body: body}.to_json
                else
                  {kind: kind, code: code, player_id: @player_id, to_player_id: to_player_id, body: body}.to_json
                end
      send_safely { @socket.send(message) }
      @traffic_log.record_sent(message.bytesize, @game_shape)
    end

    # The code the relay gave this screen, or "" when it refused or timed out.
    def wait_for_welcome : String
      select
      when code = @welcome.receive
        code
      when timeout(10.seconds)
        ""
      end
    end

    private def send_safely(&) : Nil
      @send_lock.synchronize { yield unless @socket.closed? }
    rescue IO::Error
    end

    private def read_message(message : String) : Nil
      received_at = RelayLoad.milliseconds_since_start
      @traffic_log.record_received(message.bytesize, @game_shape)
      envelope = Envelope.from_json(message)
      case envelope.kind
      when "welcome" then @welcome.send(envelope.code) rescue nil
      when "full"    then @welcome.send("") rescue nil
      when "world"   then record_world(envelope.body, received_at)
      when "peer"    then record_keyed_position(envelope.body, received_at)
      when "peers"   then record_position_batch(envelope.body, received_at)
      when "rtc_offer", "rtc_answer", "rtc_candidate"
        record_signal(envelope.body, received_at)
        hand_to_signal_handler(envelope, received_at)
      when "peer_joined", "watcher_joined"
        hand_to_signal_handler(envelope, received_at)
      end
    rescue JSON::ParseException | JSON::SerializableError
    end

    private def hand_to_signal_handler(envelope : Envelope, received_at : Float64) : Nil
      handler = @signal_handler
      handler.call(envelope, received_at) if handler
    end

    private def record_signal(body : String, received_at : Float64) : Nil
      stamp = StampedBody.from_json(body).sent_at_ms
      @traffic_log.record_signal_latency(received_at - stamp) if stamp >= 0
    end

    private def record_world(body : String, received_at : Float64) : Nil
      stamp = StampedBody.from_json(body).sent_at_ms
      @traffic_log.record_world_latency(received_at - stamp) if stamp >= 0
    end

    private def record_keyed_position(body : String, received_at : Float64) : Nil
      if body.starts_with?('[')
        record_compact_position(Array(String | Float64 | Int64).from_json(body), received_at)
      else
        stamp = StampedBody.from_json(body).sent_at_ms
        @traffic_log.record_position_latency(received_at - stamp) if stamp >= 0
      end
    end

    private def record_position_batch(body : String, received_at : Float64) : Nil
      Hash(String, Array(String | Float64 | Int64)).from_json(body).each_value do |position|
        record_compact_position(position, received_at)
      end
    end

    private def record_compact_position(position : Array(String | Float64 | Int64), received_at : Float64) : Nil
      stamp = position[5]?
      @traffic_log.record_position_latency(received_at - stamp.to_f) if stamp.is_a?(Float64 | Int64)
    end
  end

  # Opens one game (host, three guests, one TV) and keeps its phones walking
  # and its host sending worlds until the run ends. In p2p modes the host
  # offers each screen a link as the relay introduces it; the screens whose
  # links fail stay relay-fed.
  class SimulateOneGame
    # How long a browser waits for a link before it gives up on the attempt
    # (`CONNECT_TIMEOUT_MS` in web/js/direct_links.js).
    LINK_TIMEOUT = 4.seconds
    # Candidates leave in batches this far apart (`CANDIDATE_BATCH_MS`).
    CANDIDATE_BATCH = 60.milliseconds
    # How often the host passes channel positions on to the relay
    # (`POSITION_FANOUT_MS` in web/js/main.js).
    POSITION_FANOUT = 100.milliseconds

    # Set from the game's own execution context, read by the ramp's.
    @is_running = Atomic(Bool).new(false)
    getter link_plan : LinkPlan
    # How many times `perform` has started: the ramp checks every game ran once.
    @perform_count = Atomic(Int32).new(0)
    getter game_shape : GameShape

    @list_of_screens = [] of SimulatedScreen
    # The screens (by player id; the TV's is the one the relay gave it) whose
    # links never open.
    @list_of_relay_fed_screen_ids = [] of String
    @list_of_failing_screen_indexes : Array(Int32)
    @does_tv_link_open : Bool
    @does_tv_decline : Bool
    @offer_sent_at_by_screen_id = {} of String => Float64
    @offer_lock = Mutex.new
    # Positions the host heard over channels since its last `relayed_me`:
    # the latest walk x and y by guest.
    @unrelayed_walk_by_guest_id = {} of String => {Float64, Float64}
    @position_hub_lock = Mutex.new

    def initialize(@settings : RunSettings, @traffic_log : TrafficLog, @game_number : Int32)
      @link_plan = @settings.link_plan_for(@game_number)
      @list_of_failing_screen_indexes = (0...SCREENS_PER_GAME).to_a.select do |screen_index|
        @link_plan.relay_only? || @settings.screen_stays_relay_fed?(@game_number, screen_index)
      end
      @game_shape =
        if @link_plan.off?
          GameShape::Off
        elsif @link_plan.relay_only? || @list_of_failing_screen_indexes.size == SCREENS_PER_GAME
          GameShape::RelayOnly
        elsif @list_of_failing_screen_indexes.empty?
          GameShape::AllChannel
        else
          GameShape::Mixed
        end
      @does_tv_link_open = !@list_of_failing_screen_indexes.includes?(TV_INDEX)
      @does_tv_decline = !@does_tv_link_open && @settings.is_tv_the_failing_screen?
    end

    # Guests and the TV that have reported an open link.
    def screens_on_channel : Int32
      @list_of_screens.count(&.on_channel?)
    end

    def screen_count : Int32
      @list_of_screens.size
    end

    def perform_count : Int32
      @perform_count.get
    end

    def is_running? : Bool
      @is_running.get
    end

    def perform : Nil
      @perform_count.add(1)
      host = SimulatedScreen.new(@settings, @traffic_log, "p-load#{@game_number}h", @game_shape)
      host.on_signal { |envelope, received_at| act_as_host(host, envelope, received_at) } if @settings.p2p?
      host.listen
      host.say("start", body: world_body)
      code = host.wait_for_welcome
      if code.empty?
        @traffic_log.record_refused_game
        host.socket.close
        return
      end
      list_of_guests = (0...GUEST_COUNT).map do |screen_index|
        guest = SimulatedScreen.new(@settings, @traffic_log, "p-load#{@game_number}g#{screen_index + 1}", @game_shape)
        link_opens = !@list_of_failing_screen_indexes.includes?(screen_index)
        @offer_lock.synchronize { @list_of_relay_fed_screen_ids << guest.player_id } unless link_opens
        guest.on_signal { |envelope, _| act_as_screen(guest, envelope, link_opens, does_decline: false) } if @settings.p2p?
        guest.listen
        guest.say("join", code)
        guest.wait_for_welcome
        guest
      end
      tv = SimulatedScreen.new(@settings, @traffic_log, "", @game_shape)
      tv.on_signal { |envelope, _| act_as_screen(tv, envelope, @does_tv_link_open, @does_tv_decline) } if @settings.p2p?
      tv.listen
      @list_of_screens = list_of_guests + [tv]
      tv.say("watch", code)
      @is_running.set(true)
      spawn { walk(host, 0, is_host: true) }
      list_of_guests.each_with_index { |guest, index| spawn { walk(guest, index + 1, is_host: false) } }
      spawn { send_worlds(host) }
      spawn { relay_channel_positions(host) } if @settings.p2p?
    rescue ex : IO::Error | Socket::Error | RelayLoad::TLSFailure
      @traffic_log.record_refused_game
    end

    # The host offers a link to each screen the relay introduces and times
    # each answer.
    private def act_as_host(host : SimulatedScreen, envelope : Envelope, received_at : Float64) : Nil
      screen_id = envelope.player_id
      return if screen_id.empty? || screen_id == host.player_id
      case envelope.kind
      when "peer_joined"
        spawn { offer_link(host, screen_id, link_opens: !relay_fed_screen?(screen_id), does_decline: false) }
      when "watcher_joined"
        # The relay names the TV, so its fate is looked up by role, not id.
        spawn { offer_link(host, screen_id, link_opens: @does_tv_link_open, does_decline: @does_tv_decline) }
      when "rtc_answer"
        sent_at = @offer_lock.synchronize { @offer_sent_at_by_screen_id[screen_id]? }
        @traffic_log.record_handshake_latency(received_at - sent_at) if sent_at
      end
    end

    private def relay_fed_screen?(screen_id : String) : Bool
      @offer_lock.synchronize { @list_of_relay_fed_screen_ids.includes?(screen_id) }
    end

    # A guest or TV answers each offer (or declines it), and reports the link
    # once it opens. A closed offer only ends the attempt.
    private def act_as_screen(screen : SimulatedScreen, envelope : Envelope, link_opens : Bool, does_decline : Bool) : Nil
      return unless envelope.kind == "rtc_offer"
      offer = OfferAttempt.from_json(envelope.body)
      return if offer.is_closed?
      host_id = envelope.player_id
      if does_decline
        screen.say("rtc_answer", body: SignalBodies.declined_answer(offer.attempt), to_player_id: host_id)
      else
        spawn { answer_link(screen, host_id, offer.attempt, link_opens) }
      end
    rescue JSON::ParseException | JSON::SerializableError
    end

    # One link from the host's side. A link that does not open is closed
    # after the timeout and, only when the deployment has TURN, retried
    # through TURN once and closed again (direct_links.js gaveUpOn). A
    # declined offer ends there, with no closed offer.
    private def offer_link(host : SimulatedScreen, screen_id : String, link_opens : Bool, does_decline : Bool) : Nil
      first_policy = @link_plan.turn? ? "relay" : "all"
      send_offer(host, screen_id, 1, first_policy)
      return if link_opens || does_decline
      sleep LINK_TIMEOUT
      host.say("rtc_offer", body: SignalBodies.closed_offer(1), to_player_id: screen_id)
      return unless first_policy == "all" && @settings.has_turn_servers?
      send_offer(host, screen_id, 2, "relay")
      sleep LINK_TIMEOUT
      host.say("rtc_offer", body: SignalBodies.closed_offer(2), to_player_id: screen_id)
    end

    private def send_offer(host : SimulatedScreen, screen_id : String, attempt : Int32, policy : String) : Nil
      # createOffer and setLocalDescription
      sleep Random.rand(5..15).milliseconds
      @offer_lock.synchronize { @offer_sent_at_by_screen_id[screen_id] = RelayLoad.milliseconds_since_start }
      host.say("rtc_offer", body: SignalBodies.offer(policy, attempt), to_player_id: screen_id)
      send_candidates(host, screen_id, attempt, is_turn_only: policy == "relay")
    end

    private def answer_link(screen : SimulatedScreen, host_id : String, attempt : Int32, link_opens : Bool) : Nil
      sleep Random.rand(5..15).milliseconds
      screen.say("rtc_answer", body: SignalBodies.answer(attempt), to_player_id: host_id)
      is_turn_only = @link_plan.turn? || attempt > 1
      send_candidates(screen, host_id, attempt, is_turn_only)
      # A link that never opens never reports: the relay keeps feeding it.
      return unless link_opens
      # ICE checks, DTLS and SCTP before both channels open.
      sleep (is_turn_only ? Random.rand(300..800) : Random.rand(150..400)).milliseconds
      screen.report_link_open(@link_plan.status_word)
    end

    # Host (mDNS) candidates, then a server-reflexive one once STUN answers
    # when the deployment has STUN; a TURN-only attempt gathers one relay
    # candidate after its allocation.
    private def send_candidates(screen : SimulatedScreen, to_id : String, attempt : Int32, is_turn_only : Bool) : Nil
      if is_turn_only
        sleep CANDIDATE_BATCH + Random.rand(0..240).milliseconds
        screen.say("rtc_candidate", body: SignalBodies.candidates("relay", 1, attempt), to_player_id: to_id)
      else
        sleep CANDIDATE_BATCH
        screen.say("rtc_candidate", body: SignalBodies.candidates("host", 2, attempt), to_player_id: to_id)
        return unless @settings.has_turn_servers?
        sleep CANDIDATE_BATCH + Random.rand(0..60).milliseconds
        screen.say("rtc_candidate", body: SignalBodies.candidates("srflx", 1, attempt), to_player_id: to_id)
      end
    end

    # Whether any guest or TV still depends on the relay (main.js
    # `hasRelayFedScreens`).
    private def has_relay_fed_screens? : Bool
      !@list_of_screens.all?(&.on_channel?)
    end

    # The relay hears a position only from a screen it still feeds, and the
    # host's own only while some screen is still relay-fed (main.js
    # `sharePosition`).
    private def relay_needs_position_from?(phone : SimulatedScreen, is_host : Bool) : Bool
      return !phone.on_channel? unless is_host
      has_relay_fed_screens?
    end

    private def walk(phone : SimulatedScreen, seat : Int32, is_host : Bool) : Nil
      every = (1.0 / @settings.positions_per_second).seconds
      sleep (every.total_seconds * Random.rand).seconds
      step = 0
      until phone.socket.closed?
        step += 1
        walk_x = (40.0 + (step % 120) * 1.2 + seat * 8).round(1)
        walk_y = (60.0 + seat * 10).round(1)
        if relay_needs_position_from?(phone, is_host)
          stamp = RelayLoad.milliseconds_since_start.round(1)
          body = if @settings.compact?
                   %([#{@settings.place_name.to_json},#{walk_x},#{walk_y},"r",1,#{stamp}])
                 else
                   {place: @settings.place_name, x: walk_x, y: walk_y, facing: "right", moving: true, t: stamp}.to_json
                 end
          phone.say("me", body: body)
        elsif !is_host
          # Over the channel to the host, which keeps it for its next fan-out.
          @position_hub_lock.synchronize { @unrelayed_walk_by_guest_id[phone.player_id] = {walk_x, walk_y} }
        end
        sleep every
      end
    end

    # Every 100 ms, while some screen is relay-fed, the host passes the
    # positions its channel guests sent since the last pass to the relay as
    # one `relayed_me` (always compact, as main.js keeps them). Each carries
    # the host's send time, so a relay-fed screen's latency is the relay leg.
    private def relay_channel_positions(host : SimulatedScreen) : Nil
      until host.socket.closed?
        sleep POSITION_FANOUT
        next unless has_relay_fed_screens?
        list_of_walks = @position_hub_lock.synchronize do
          walks = @unrelayed_walk_by_guest_id.to_a
          @unrelayed_walk_by_guest_id.clear
          walks
        end
        next if list_of_walks.empty?
        stamp = RelayLoad.milliseconds_since_start.round(1)
        body = JSON.build do |json|
          json.object do
            list_of_walks.each do |guest_id, (walk_x, walk_y)|
              json.field(guest_id) do
                json.array do
                  json.string @settings.place_name
                  json.number walk_x
                  json.number walk_y
                  json.string "r"
                  json.number 1
                  json.number stamp
                end
              end
            end
          end
        end
        host.say("relayed_me", body: body)
        @traffic_log.record_relayed_positions
      end
    end

    # Every snapshot goes to the relay, links or not: it keeps the latest
    # world for handoff and reconnects. The rate depends on whether every
    # screen is on a channel right now.
    private def send_worlds(host : SimulatedScreen) : Nil
      until host.socket.closed?
        rate = has_relay_fed_screens? ? @settings.snapshots_per_second : @settings.snapshots_per_second_all_channel
        sleep (1.0 / rate).seconds
        host.say("snapshot", body: world_body)
      end
    end

    private def world_body : String
      stamp = RelayLoad.milliseconds_since_start.round(1)
      %({"t":#{stamp},"pad":"#{"w" * @settings.world_bytes}"})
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
                tcp_nodelay: @settings.tcp_nodelay? ? "on" : "off"}.to_json
      write_line(report, header)
      last_healthy_step = 0
      @settings.list_of_game_steps.each do |target|
        open_games_until(target)
        sleep @settings.warmup_seconds.seconds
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
      STDOUT.puts(line)
      STDOUT.flush
      return unless report
      report.puts(line)
      report.flush
    end

    # Opens games until *target* are open, each started once in the next
    # worker's context.
    def open_games_until(target : Int32) : Nil
      while @list_of_games.size < target
        game = SimulateOneGame.new(@settings, @traffic_log, @settings.game_offset + @list_of_games.size)
        @list_of_games << game
        start_game(@list_of_contexts[@list_of_games.size % @list_of_contexts.size], game)
        sleep 15.milliseconds
      end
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
      sleep @settings.step_seconds.seconds
      elapsed = (Time.instant - started).total_seconds
      counts = @traffic_log.take_counts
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
        "p2p"                      => @settings.p2p_mode.to_s.downcase,
        "relay_out_messages_per_s" => (counts.messages_received / elapsed).round(1),
        "relay_out_kib_per_s"      => (counts.bytes_received / elapsed / 1024).round(1),
        "relay_in_messages_per_s"  => (counts.messages_sent / elapsed).round(1),
        "relay_in_kib_per_s"       => (counts.bytes_sent / elapsed / 1024).round(1),
        "position_p50_ms"          => percentile(counts.list_of_position_latencies, 0.50),
        "position_p95_ms"          => percentile(counts.list_of_position_latencies, 0.95),
        # Only relay-fed screens get worlds from the relay.
        "world_p50_ms"       => percentile(counts.list_of_world_latencies, 0.50),
        "world_p95_ms"       => percentile(counts.list_of_world_latencies, 0.95),
        "world_samples"      => counts.list_of_world_latencies.size,
        "signal_p95_ms"      => percentile(list_of_signal_latencies, 0.95),
        "signal_samples"     => list_of_signal_latencies.size,
        "handshake_p95_ms"   => percentile(list_of_handshake_latencies, 0.95),
        "handshake_samples"  => list_of_handshake_latencies.size,
        "screens"            => @list_of_games.sum(&.screen_count),
        "screens_on_channel" => @list_of_games.sum(&.screens_on_channel),
        # Host `relayed_me` messages a second, all games together.
        "relayed_me_per_s"  => (counts.relayed_position_messages / elapsed).round(1),
        "relay_cpu_percent" => ((relay_after.cpu_seconds - relay_before.cpu_seconds) / elapsed * 100).round(1),
        "relay_rss_mib"     => (relay_after.resident_kib / 1024.0).round(1),
        "caddy_cpu_percent" => ((caddy_after.cpu_seconds - caddy_before.cpu_seconds) / elapsed * 100).round(1),
        "caddy_rss_mib"     => (caddy_after.resident_kib / 1024.0).round(1),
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

    # Why the ramp stops here, or nil to go on: the CPU target, the
    # generator itself near the threads it may use, or a latency past its
    # limit.
    private def strain_reason(line : Hash(String, Float64 | Int32 | String)) : String?
      position_p95 = line["position_p95_ms"].as?(Float64) || 0.0
      world_p95 = line["world_p95_ms"].as?(Float64) || 0.0
      cpu = line["combined_cpu_percent"].as?(Float64) || 0.0
      generator_cpu = line["generator_cpu_percent"].as?(Float64) || 0.0
      return "cpu_target" if cpu >= @settings.cpu_limit_percent
      return "generator_cpu" if generator_cpu >= @settings.generator_cpu_limit_percent
      return "position_latency" if position_p95 > @settings.latency_limit_ms + @settings.position_allowance_ms
      return "world_latency" if world_p95 > @settings.latency_limit_ms
    end

    private def percentile(list_of_values : Array(Float64), fraction : Float64) : Float64
      return 0.0 if list_of_values.empty?
      sorted = list_of_values.sort
      sorted[((sorted.size - 1) * fraction).round.to_i].round(1)
    end
  end
end

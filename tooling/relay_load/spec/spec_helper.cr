# Specs for the load generator: they require the generator itself (not the
# relay_load command in relay_load_main.cr), so no run starts.
#
#   crystal-alpha spec lib/amber_game_kit/tooling/relay_load/spec
ENV["AMBER_ENV"] ||= "test"

require "spec"
require "socket"
require "../relay_load"
# The kit relay itself, so a spec can run a load against a real Registry.
require "../../../src/amber_game_kit/relay"
require "file_utils"
require "../../../spec/support/spec_certificate_chain"

# Builders shared by the relay_load specs.
module RelayLoadSpec
  # A loopback WebSocket URL nothing listens on: every connection is refused
  # at once, so a game's `perform` takes its refused-game path.
  def self.refusing_relay_url : String
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    "ws://127.0.0.1:#{port}/sample_game/ws"
  end

  def self.settings_against_a_refusing_relay(worker_count : Int32 = 1) : RelayLoad::RunSettings
    settings = RelayLoad::RunSettings.new
    settings.relay_url = refusing_relay_url
    settings.worker_count = worker_count
    settings
  end

  # Keeps *context*'s one thread busy for *duration* without yielding, as the
  # TLS handshake burst did: fibers spawned meanwhile start only after it.
  def self.occupy(context : Fiber::ExecutionContext::Concurrent, duration : Time::Span) : Nil
    context.spawn do
      deadline = Time.instant + duration
      while Time.instant < deadline
      end
    end
  end

  # Waits until *list_of_games* have performed *count* times in all, or
  # *timeout* passes, then a little longer so a doubled start shows too.
  def self.wait_for_performs(list_of_games : Array(RelayLoad::SimulateOneGame), count : Int32, timeout : Time::Span = 5.seconds) : Nil
    deadline = Time.instant + timeout
    until list_of_games.sum(&.perform_count) >= count || Time.instant > deadline
      sleep 10.milliseconds
    end
    sleep 100.milliseconds
  end
end

# A kit relay in this process: a real `AmberGameKit::Relay::Registry` behind
# a WebSocket handler that hands it each frame as
# `AmberGameKit::Relay::GameSocket` does (message rate, then `handle`, and
# `release` when the socket closes). By default a plain HTTP::Server on ws://;
# with *serves_tls* Amber's `DualProtocolServer` on wss:// (TLS 1.3, ALPN
# h2 and http/1.1) with Amber's socket handler, which takes WebSockets over
# HTTP/2 (RFC 8441) unless *allows_extended_connect* is false.
class KitRelayForSpec
  SECRET_KEY_BASE = "agentc-placeholder:relay-load-spec-secret-key-base"

  getter registry : AmberGameKit::Relay::Registry
  getter relay_url : String
  # The CA a wss:// relay's certificate chains to; empty for ws://.
  getter ca_file : String = ""
  @server : HTTP::Server
  @certificate_directory : String? = nil

  # *swallows_positions*: a relay that takes every `position` and passes none
  # on, as one that stalled would, so no later message shows a gap.
  # *drops_every_nth_position*: a relay that passes positions on but drops
  # every Nth one it receives (0 drops none), so the next position shows a gap
  # whatever rate the machine running the spec manages.
  # *answers_a_position_with_bytes*: a relay that answers each socket's first
  # `position` with one text message of that many bytes (0 sends none), so a
  # phone whose message limit is smaller gets a WebSocket protocol error.
  def initialize(game_limits : AmberGameKit::Relay::GameLimits = AmberGameKit::Relay::GameLimits.new,
                 swallows_positions : Bool = false, drops_every_nth_position : Int32 = 0,
                 serves_tls : Bool = false, allows_extended_connect : Bool = true,
                 answers_a_position_with_bytes : Int32 = 0)
    message_kind_set = AmberGameKit::Relay::MessageKindSet.for_game(game_limits)
    @registry = AmberGameKit::Relay::Registry.new(message_kind_set, game_limits, secret_key_base: SECRET_KEY_BASE)
    registry = @registry
    position_count = Atomic(Int32).new(0)
    answered_sockets = Set(HTTP::WebSocket).new
    answered_sockets_lock = Mutex.new
    on_socket = ->(socket : HTTP::WebSocket) do
      socket.on_message do |message|
        is_a_position = message.includes?(%("kind":"position"))
        if is_a_position && answers_a_position_with_bytes > 0
          is_first_position = answered_sockets_lock.synchronize { answered_sockets.add?(socket) }
          socket.send("x" * answers_a_position_with_bytes) if is_first_position
        end
        next if swallows_positions && is_a_position
        if is_a_position && drops_every_nth_position > 0
          next if (position_count.add(1) + 1) % drops_every_nth_position == 0
        end
        KitRelayForSpec.hand_over(registry, socket, message)
      end
      socket.on_close { registry.release(socket) }
      nil
    end
    if serves_tls
      directory = File.tempname("relay_load_spec_tls")
      @certificate_directory = directory
      chain = SpecCertificateChain.make(directory)
      @ca_file = chain.ca_file
      http2_settings = Amber::Configuration::HTTP2Config.new
      http2_settings.allows_extended_connect = allows_extended_connect
      handler = Amber::WebSockets::Server::Handler.new("/sample_game/ws") { |socket, _context| on_socket.call(socket) }
      @server = Amber::HTTP2::DualProtocolServer.new(handler, http2_settings)
      address = Amber::TLS::Backend.bind_listener(@server, "127.0.0.1", 0, chain.key_file, chain.chain_file, false)
      @relay_url = "wss://localhost:#{address.port}/sample_game/ws"
    else
      handler = HTTP::WebSocketHandler.new { |socket, _context| on_socket.call(socket) }
      @server = HTTP::Server.new([handler] of HTTP::Handler)
      address = @server.bind_tcp("127.0.0.1", 0)
      @relay_url = "ws://127.0.0.1:#{address.port}/sample_game/ws"
    end
    server = @server
    spawn { server.listen }
  end

  def self.hand_over(registry : AmberGameKit::Relay::Registry, socket : HTTP::WebSocket, message : String) : Nil
    verdict = registry.judge_message_rate(socket)
    return if verdict.dropped?
    if verdict.close_socket?
      socket.close(HTTP::WebSocket::CloseCode::PolicyViolation, "too many messages")
      return
    end
    registry.handle(AmberGameKit::Relay::Envelope.from_json(message), socket)
  rescue JSON::ParseException | JSON::SerializableError
  end

  # Settings for a short run against this relay: *steps* game counts, each
  # measured for *step_seconds*, its lines appended to *report_path*.
  def run_settings(list_of_game_steps : Array(Int32), report_path : String, step_seconds : Int32 = 2) : RelayLoad::RunSettings
    settings = RelayLoad::RunSettings.new
    settings.relay_url = relay_url
    settings.ca_file = ca_file
    settings.list_of_game_steps = list_of_game_steps
    settings.step_seconds = step_seconds
    settings.warmup_seconds = 1
    settings.worker_count = 2
    settings.report_path = report_path
    settings.is_echoing_report_lines = false
    # Latency on a loaded laptop is not what these specs judge.
    settings.latency_limit_ms = 10_000.0
    settings.cpu_limit_percent = 10_000.0
    settings.generator_cpu_limit_percent = 10_000.0
    settings
  end

  def close : Nil
    @server.close
    @certificate_directory.try { |directory| FileUtils.rm_rf(directory) }
  end

  # The step lines (those with a game count) of the report at *path*.
  def self.list_of_step_lines(path : String) : Array(StepLine)
    File.read_lines(path).select(&.includes?(%("games":))).map { |line| StepLine.from_json(line) }
  end

  # The fields of one report step line these specs judge; a field the
  # report lacks reads -1.
  struct StepLine
    include JSON::Serializable
    getter games : Int32
    getter games_running : Int32 = -1
    getter games_refused : Int32 = -1
    getter world_samples : Int32 = -1
    getter position_samples : Int32 = -1
    getter signal_samples : Int32 = -1
    getter handshake_samples : Int32 = -1
    getter screens : Int32 = -1
    getter screens_on_channel : Int32 = -1
    getter messages_lost : Int32 = -1
    getter messages_undelivered : Int32 = -1
    getter phones_gone : Int32 = -1
    getter generator_errors : Int32 = -1
    getter games_with_lost_messages : Int32 = -1
    getter delivery_p99_ms : Float64 = -1.0
    getter delivery_samples : Int32 = -1
    getter measured_from_unix_s : Float64 = -1.0
    getter measured_to_unix_s : Float64 = -1.0
    getter transport : String = ""
    getter sockets_over_h1 : Int32 = -1
    getter sockets_over_h2 : Int32 = -1
  end

  # Waits until the block is true or *timeout* passes.
  def self.wait_until(timeout : Time::Span = 5.seconds, & : -> Bool) : Nil
    deadline = Time.instant + timeout
    until yield || Time.instant > deadline
      sleep 20.milliseconds
    end
  end
end

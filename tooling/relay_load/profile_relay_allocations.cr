# Counts the bytes the relay allocates per relayed message, line by line of
# its message path, in one process with no network: a room of four, the
# generator's compact positions and 2,500-byte worlds as masked client
# frames, read by Amber's socket reader exactly as the relay reads them.
#
#   crystal-alpha build --release -Dwithout_mt tooling/relay_load/profile_relay_allocations.cr -o build/profile_relay_allocations
#   build/profile_relay_allocations [MESSAGES]
#
# Each stage's figure is the change in `GC.stats.total_bytes` across that
# stage, summed over every message and divided by the message count. Run it
# from sample_game/relay so lib/ resolves amber.
ENV["AMBER_ENV"] ||= "test"
require "amber"
require "../../src/amber_game_kit/relay"

AmberGameKit::Relay.register_settings

# An IO that takes every write and keeps nothing: the phone at the far end.
class DiscardingIO < IO
  getter bytes_written = 0_i64
  # While true, writes are kept here too (to read the room code at setup).
  property? keeps_writes = false
  getter kept = IO::Memory.new

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @bytes_written += slice.size
    @kept.write(slice) if keeps_writes?
  end
end

module ProfileRelayAllocations
  LIST_OF_STAGES = %w[frame_read judge_message_rate envelope_parse registry_handle]

  @@bytes_by_stage = Hash(String, Int64).new(0_i64)
  @@mark = 0_u64

  def self.start_stage : Nil
    @@mark = GC.stats.total_bytes
  end

  def self.end_stage(stage : String) : Nil
    now = GC.stats.total_bytes
    @@bytes_by_stage[stage] += (now - @@mark).to_i64
    @@mark = GC.stats.total_bytes
  end

  def self.bytes_by_stage
    @@bytes_by_stage
  end

  # A client frame (masked, as a browser sends) carrying *text*.
  def self.client_frame(text : String) : Bytes
    io = IO::Memory.new
    HTTP::WebSocket::Protocol.new(io, masked: true).send(text)
    io.to_slice
  end
end

message_count = (ARGV[0]? || "20000").to_i
game_limits = AmberGameKit::Relay::GameLimits.new
kind_set = AmberGameKit::Relay::MessageKindSet.for_game(game_limits, [] of AmberGameKit::Relay::MessageKind)
registry = AmberGameKit::Relay::Registry.new(kind_set, game_limits, AmberGameKit::Relay::WebrtcSettings.new,
  secret_key_base: "agentc-placeholder:profile-secret-key-base")

list_of_sinks = Array(DiscardingIO).new
list_of_sockets = Array(HTTP::WebSocket).new
4.times do
  sink = DiscardingIO.new
  list_of_sinks << sink
  {% if Amber::WebSockets.has_constant?(:Connection) %}
    list_of_sockets << Amber::WebSockets::Connection.new(sink)
  {% else %}
    list_of_sockets << HTTP::WebSocket.new(sink)
  {% end %}
end
host_sink = list_of_sinks[0]
host_sink.keeps_writes = true
registry.handle(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1"), list_of_sockets[0])
host_sink.keeps_writes = false
reader = HTTP::WebSocket::Protocol.new(IO::Memory.new(host_sink.kept.to_slice), masked: true)
buffer = Bytes.new(65_536)
welcome_frame = reader.receive(buffer)
code = AmberGameKit::Relay::Envelope.from_json(String.new(buffer[0, welcome_frame.size])).code
3.times { |seat| registry.handle(AmberGameKit::Relay::Envelope.new("join", code, "guest#{seat}"), list_of_sockets[seat + 1]) }

# The envelopes as phones send them (web/kit/relay_link.js and relay_load:
# only the fields they set). Six positions a second per phone and 2.61 worlds a second per host: about
# one world for every nine positions, as the generator sends them.
list_of_frames = [] of Bytes
9.times do |index|
  position_body = {"start", 12.5 + index, 40.25, "r", 1, 1234.5 + index, 77 + index}.to_json
  text = {kind: "position", code: code, body: position_body}.to_json
  list_of_frames << ProfileRelayAllocations.client_frame(text)
end
world_body = {t: 1234.5, n: 12, pad: "w" * 2500}.to_json
list_of_frames << ProfileRelayAllocations.client_frame({kind: "snapshot", code: code, body: world_body, world_order: 12}.to_json)

# Every frame comes through Amber's socket reader, as on the relay.
stream = IO::Memory.new
(message_count // list_of_frames.size).times do
  list_of_frames.each { |frame| stream.write(frame) }
end
stream.rewind
# The host sends both kinds; each reaches the three guests.
sender_socket = list_of_sockets[0]
messages_handled = 0
messages_dropped = 0
clock_start = Time.instant
server_side = {% if Amber::WebSockets.has_constant?(:Connection) %}
                Amber::WebSockets::Connection.new(Amber::WebSockets::BoundedProtocol.new(stream, 61_440, sync_close: false))
              {% else %}
                HTTP::WebSocket.new(Amber::WebSockets::BoundedProtocol.new(stream, 61_440, sync_close: false))
              {% end %}
{% if Amber::WebSockets.has_constant?(:Connection) %}
  # As GameSocket#on_text_bytes: a game message in the narrow form goes on
  # from its frame; any other is read as an Envelope.
  server_side.on_text_bytes do |payload|
    ProfileRelayAllocations.end_stage("frame_read")
    now = clock_start + (messages_handled * 100).milliseconds
    verdict = registry.judge_message_rate(sender_socket, now)
    ProfileRelayAllocations.end_stage("judge_message_rate")
    if verdict.dropped?
      messages_dropped += 1
    elsif !registry.pass_on_game_message_frame(payload, sender_socket, now)
      registry.handle(AmberGameKit::Relay::Envelope.from_json(String.new(payload)), sender_socket, now)
      ProfileRelayAllocations.end_stage("envelope_fallback")
    end
    ProfileRelayAllocations.end_stage("pass_on_game_message_frame")
    messages_handled += 1
  end
{% else %}
  server_side.on_message do |message|
    ProfileRelayAllocations.end_stage("frame_read")
    # A clock 100 ms apart per message keeps every allowance full.
    now = clock_start + (messages_handled * 100).milliseconds
    verdict = registry.judge_message_rate(sender_socket, now)
    ProfileRelayAllocations.end_stage("judge_message_rate")
    envelope = AmberGameKit::Relay::Envelope.from_json(message)
    ProfileRelayAllocations.end_stage("envelope_parse")
    registry.handle(envelope, sender_socket, now) unless verdict.dropped?
    messages_dropped += 1 if verdict.dropped?
    ProfileRelayAllocations.end_stage("registry_handle")
    messages_handled += 1
  end
{% end %}
GC.collect
ProfileRelayAllocations.start_stage
begin
  server_side.run
rescue IO::EOFError
end

deliveries = list_of_sinks.sum(&.bytes_written)
total = ProfileRelayAllocations.bytes_by_stage.values.sum
puts({"messages_handled" => messages_handled, "bytes_per_message" => (total / messages_handled).round(1),
      "messages_dropped" => messages_dropped, "bytes_written_to_phones" => deliveries,
      "bytes_per_message_by_stage" => ProfileRelayAllocations.bytes_by_stage.transform_values { |bytes| (bytes / messages_handled).round(1) }}.to_pretty_json)

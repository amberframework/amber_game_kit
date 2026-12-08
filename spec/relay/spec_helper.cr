ENV["AMBER_ENV"] ||= "test"

require "spec"
require "amber"
require "../../src/amber_game_kit/relay"

# Relay specs build their own registries; the settings types are registered
# as a game's initializer would.
AmberGameKit::Relay.register_settings

SPEC_SECRET_KEY_BASE = "agentc-placeholder:spec-secret-key-base"

# A WebSocket whose outgoing frames land in memory, so specs can read what the
# relay sent to a phone; one of Amber's connections, as the relay's sockets are.
def memory_socket : {HTTP::WebSocket, IO::Memory}
  io = IO::Memory.new
  {Amber::WebSockets::Connection.new(io).as(HTTP::WebSocket), io}
end

def sent_envelopes(io : IO::Memory) : Array(AmberGameKit::Relay::Envelope)
  list_of_envelopes = [] of AmberGameKit::Relay::Envelope
  reader = IO::Memory.new(io.to_slice)
  protocol = HTTP::WebSocket::Protocol.new(reader, masked: true) # reads as the client side does
  buffer = Bytes.new(262_144)
  loop do
    info = protocol.receive(buffer)
    break if info.opcode.close?
    list_of_envelopes << AmberGameKit::Relay::Envelope.from_json(String.new(buffer[0, info.size]))
  rescue IO::EOFError
    break
  end
  list_of_envelopes
end

def sent_kinds(io : IO::Memory) : Array(String)
  sent_envelopes(io).map(&.kind)
end

def spec_registry(game_limits : AmberGameKit::Relay::GameLimits = AmberGameKit::Relay::GameLimits.new,
                  list_of_game_kinds : Array(AmberGameKit::Relay::MessageKind) = [] of AmberGameKit::Relay::MessageKind,
                  webrtc_settings : AmberGameKit::Relay::WebrtcSettings = AmberGameKit::Relay::WebrtcSettings.new) : AmberGameKit::Relay::Registry
  kind_set = AmberGameKit::Relay::MessageKindSet.for_game(game_limits, list_of_game_kinds)
  AmberGameKit::Relay::Registry.new(kind_set, game_limits, webrtc_settings, secret_key_base: SPEC_SECRET_KEY_BASE)
end

# Opens a room for world *world_identifier* and seats *guest_count* guests;
# returns its code and every phone's socket and output, host first.
def open_room_with_guests(registry : AmberGameKit::Relay::Registry, guest_count : Int32,
                          world_identifier : String = "world-1") : {String, Array({HTTP::WebSocket, IO::Memory})}
  host = memory_socket
  registry.handle(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: world_identifier), host[0])
  code = sent_envelopes(host[1]).first.code
  list_of_phones = [host]
  guest_count.times do |seat|
    guest = memory_socket
    registry.handle(AmberGameKit::Relay::Envelope.new("join", code, "guest#{seat}"), guest[0])
    list_of_phones << guest
  end
  {code, list_of_phones}
end

# The close code the relay sent on *io*, or nil when it sent no close frame.
def close_code_sent(io : IO::Memory) : Int32?
  reader = IO::Memory.new(io.to_slice)
  protocol = HTTP::WebSocket::Protocol.new(reader, masked: true)
  buffer = Bytes.new(262_144)
  loop do
    frame_info = protocol.receive(buffer)
    return IO::ByteFormat::BigEndian.decode(UInt16, buffer[0, 2]).to_i if frame_info.opcode.close? && frame_info.size >= 2
  rescue IO::EOFError
    return nil
  end
end

class AmberGameKit::Relay::Registry
  def listener_route_count_for_spec : Int32
    @lock.synchronize { @listener_route_by_socket.size }
  end
end

# Specs that serve real sockets install their registry (GameSocket reads the
# installed one); this puts the module back as a fresh boot finds it, so
# boot_spec's "raises until a registry is installed" holds in any file order.
module AmberGameKit::Relay
  def self.forget_installed_registry_for_spec : Nil
    @@registry = nil
  end
end

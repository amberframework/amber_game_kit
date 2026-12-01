require "./spec_helper"

include AmberGameKit::Relay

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

# Review 4: R4-m3 (the replaced socket is told), R4-m1 (a reopen remembers
# the save's players) and R4-n2 (one spelling per token).
describe Registry do
  describe "the same player sitting down on a new socket (R4-m3)" do
    it "tells the old socket seat_moved and closes it, and the new socket holds the seat" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      first_tab, first_tab_io = phones[1]
      seat_token = sent_envelopes(first_tab_io).find! { |envelope| envelope.kind == "welcome" }.seat_token

      second_tab, second_tab_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: seat_token), second_tab)

      sent_envelopes(second_tab_io).find! { |envelope| envelope.kind == "welcome" }.seat_proven?.should be_true
      sent_envelopes(first_tab_io).last.kind.should eq("seat_moved")
      first_tab.closed?.should be_true
      close_code_sent(first_tab_io).should eq(Registry::SEAT_MOVED_CLOSE_CODE)
      second_tab.closed?.should be_false

      # The host's snapshot reaches the new tab only.
      kind_set = MessageKindSet.for_game(GameLimits.new, [] of MessageKind)
      kind_set["snapshot"]?.should_not be_nil
      registry.handle(Envelope.new("snapshot", code, body: %({"turn":1})), phones[0][0])
      sent_envelopes(second_tab_io).last.kind.should eq("snapshot")
    end

    it "keeps a socket open that sends its own join again" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      guest, guest_io = phones[1]
      seat_token = sent_envelopes(guest_io).find! { |envelope| envelope.kind == "welcome" }.seat_token
      registry.handle(Envelope.new("join", code, "guest0", seat_token: seat_token), guest)
      guest.closed?.should be_false
      sent_kinds(guest_io).should_not contain("seat_moved")
    end
  end

  describe "a reopen that names the players its save holds (R4-m1)" do
    it "refuses a stranger who claims a former guest's id after a restart, and seats the guest's own token" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      host_welcome = sent_envelopes(phones[0][1]).first
      guest_token = sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "welcome" }.seat_token

      restarted = spec_registry
      host, _host_io = memory_socket
      restarted.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        list_of_player_ids: ["host", "guest0"]), host)
      restarted.has_room?(code).should be_true

      squatter, squatter_io = memory_socket
      restarted.handle(Envelope.new("join", code, "guest0"), squatter)
      sent_envelopes(squatter_io).first.body.should eq(Registry::SEAT_TAKEN)

      guest, guest_io = memory_socket
      restarted.handle(Envelope.new("join", code, "guest0", seat_token: guest_token), guest)
      welcome = sent_envelopes(guest_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.seat_proven?.should be_true
      welcome.role.should eq("guest")
    end

    it "remembers nothing from an open without a valid reopen token" do
      registry = spec_registry
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", "BCDF", "host", world_identifier: "world-1", reopen_token: "agentc-placeholder:forged",
        list_of_player_ids: ["host", "friend"]), host)
      code = sent_envelopes(host_io).first.code

      friend, friend_io = memory_socket
      registry.handle(Envelope.new("join", code, "friend"), friend)
      sent_envelopes(friend_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("guest")
    end

    it "keeps only well-formed ids, at most the room's remembered-id limit" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      reopen_token = sent_envelopes(phones[0][1]).first.reopen_token
      restarted = spec_registry
      host, _host_io = memory_socket
      many_ids = (0...(Registry::MAX_REMEMBERED_PLAYER_IDS + 10)).map { |index| "p-#{index}" }
      restarted.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: reopen_token,
        list_of_player_ids: ["Bad Id!"] + many_ids), host)

      bad, bad_io = memory_socket
      restarted.handle(Envelope.new("join", code, "p-0"), bad)
      sent_envelopes(bad_io).first.body.should eq(Registry::SEAT_TAKEN)
      past_limit, past_limit_io = memory_socket
      restarted.handle(Envelope.new("join", code, "p-#{Registry::MAX_REMEMBERED_PLAYER_IDS + 5}"), past_limit)
      sent_envelopes(past_limit_io).first.kind.should eq("welcome")
    end
  end

  describe "token spellings (R4-n2)" do
    it "accepts only plain digits before the dot" do
      now = Time.utc
      seat_issuer = SeatToken.new(SPEC_SECRET_KEY_BASE)
      reopen_issuer = ReopenToken.new(SPEC_SECRET_KEY_BASE)
      seat = seat_issuer.issue("BCDF", "world-1", "alice", now + 1.hour)
      reopen = reopen_issuer.issue("BCDF", "world-1", now + 1.hour)
      seat_issuer.valid?(seat, "BCDF", "world-1", "alice", now).should be_true
      reopen_issuer.valid?(reopen, "BCDF", "world-1", now).should be_true
      ["+", " ", "0"].each do |prefix|
        seat_issuer.valid?(prefix + seat, "BCDF", "world-1", "alice", now).should be_false
        reopen_issuer.valid?(prefix + reopen, "BCDF", "world-1", now).should be_false
      end
      seat_issuer.valid?(seat.sub('.', "_."), "BCDF", "world-1", "alice", now).should be_false
    end
  end
end

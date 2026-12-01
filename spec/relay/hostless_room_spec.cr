require "./spec_helper"

include AmberGameKit::Relay

# Opens a room as "host", then lets the host's phone go, so the room waits
# hostless. Returns the code and the host's welcome.
def open_and_leave_hostless(registry : Registry) : {String, Envelope}
  host, host_io = memory_socket
  registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1", body: %({"turn":3})), host)
  welcome = sent_envelopes(host_io).first
  registry.release(host)
  {welcome.code, welcome}
end

describe Registry do
  describe "a room with no connected host" do
    it "seats a stranger who knows only the code as a guest, without the world or a reopen token" do
      registry = spec_registry
      code, _owner_welcome = open_and_leave_hostless(registry)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)

      welcome = sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("guest")
      welcome.reopen_token.should be_empty
      welcome.body.should be_empty
      welcome.host_player_id.should eq("host")
    end

    it "gives the host role back to the owner's reopen, and the waiting stranger stays a guest" do
      registry = spec_registry
      code, owner_welcome = open_and_leave_hostless(registry)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)

      owner, owner_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: owner_welcome.reopen_token,
        seat_token: owner_welcome.seat_token), owner)
      welcome = sent_envelopes(owner_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("host")
      welcome.reopen_token.should_not be_empty

      sent_envelopes(stranger_io).none? { |envelope| envelope.role == "host" || !envelope.reopen_token.empty? }.should be_true
      registry.handle(Envelope.new("snapshot", body: %({"turn":9})), stranger)
      sent_envelopes(owner_io).none? { |envelope| envelope.kind == "snapshot" }.should be_true
    end

    it "gives the host role to the owner who rejoins with only its seat token" do
      registry = spec_registry
      code, owner_welcome = open_and_leave_hostless(registry)
      owner, owner_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: owner_welcome.seat_token), owner)
      sent_envelopes(owner_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("host")
    end

    it "gives the host role to a former guest that proves its seat" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      guest_seat_token = sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "welcome" }.seat_token
      registry.release(phones[1][0])
      registry.release(phones[0][0])

      returning, returning_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: guest_seat_token), returning)
      welcome = sent_envelopes(returning_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("host")
      welcome.reopen_token.should_not be_empty
    end

    it "keeps a stranger who rejoins a hostless room with its own seat token a guest, without the world or a reopen token" do
      registry = spec_registry
      code, _owner_welcome = open_and_leave_hostless(registry)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)
      first_welcome = sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }
      registry.handle(Envelope.new("join", code, "stranger", seat_token: first_welcome.seat_token), stranger)

      list_of_welcomes = sent_envelopes(stranger_io).select { |envelope| envelope.kind == "welcome" }
      list_of_welcomes.size.should eq(2)
      second_welcome = list_of_welcomes.last
      second_welcome.role.should eq("guest")
      second_welcome.reopen_token.should be_empty
      second_welcome.body.should be_empty
      second_welcome.host_player_id.should eq("host")
    end

    it "gives the host role to the owner's reopen after a stranger rejoined with its own seat token" do
      registry = spec_registry
      code, owner_welcome = open_and_leave_hostless(registry)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)
      first_welcome = sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }
      registry.handle(Envelope.new("join", code, "stranger", seat_token: first_welcome.seat_token), stranger)

      owner, owner_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: owner_welcome.reopen_token,
        seat_token: owner_welcome.seat_token), owner)
      welcome = sent_envelopes(owner_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("host")
      welcome.reopen_token.should_not be_empty
      welcome.body.should eq(%({"turn":3}))
      sent_envelopes(stranger_io).none? { |envelope| envelope.role == "host" || !envelope.reopen_token.empty? }.should be_true
    end

    # Review 2 proof scenario (R1), end to end: open, drop, stranger joins,
    # stranger rejoins with its own seat token, owner reopens.
    it "keeps the host role, the world and the reopen token with the owner when a stranger tries the seat-token bypass" do
      registry = spec_registry
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1", body: %({"turn":3})), host)
      owner_welcome = sent_envelopes(host_io).first
      code = owner_welcome.code
      registry.release(host)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)
      stranger_welcome = sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }
      registry.handle(Envelope.new("join", code, "stranger", seat_token: stranger_welcome.seat_token), stranger)
      owner, owner_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: owner_welcome.reopen_token,
        seat_token: owner_welcome.seat_token), owner)

      sent_envelopes(stranger_io).select { |envelope| envelope.kind == "welcome" }.map(&.role).should eq(["guest", "guest"])
      sent_envelopes(stranger_io).none? { |envelope| envelope.kind == "welcome" && envelope.body == %({"turn":3}) }.should be_true
      sent_envelopes(stranger_io).none? { |envelope| !envelope.reopen_token.empty? }.should be_true
      sent_envelopes(owner_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("host")
    end

    it "withholds the host role from a seat token another world issued" do
      registry = spec_registry
      code, _owner_welcome = open_and_leave_hostless(registry)
      foreign_token = registry.seat_token.issue(code, "world-2", "stranger", Time.utc + 1.hour)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger", seat_token: foreign_token), stranger)
      sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("guest")
    end
  end

  describe ".new" do
    it "refuses an empty or short secret_key_base" do
      kind_set = MessageKindSet.for_game(GameLimits.new, [] of MessageKind)
      expect_raises(SettingsRefused, /secret_key_base/) { Registry.new(kind_set, secret_key_base: "") }
      expect_raises(SettingsRefused, /secret_key_base/) { Registry.new(kind_set, secret_key_base: "agentc-placeholder:short") }
      Registry.new(kind_set, secret_key_base: SPEC_SECRET_KEY_BASE).room_count.should eq(0)
    end
  end
end

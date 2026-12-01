require "./spec_helper"
require "log/spec"

include AmberGameKit::Relay

describe HandHostRoleToNextScreen do
  describe "#perform" do
    it "hands the host role to the next seat in join order" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      list_of_seats = %w[alice bob carol].map { |player_id| Seat.new(player_id, memory_socket[0], now) }
      list_of_seats.each { |seat| room.add_seat(seat, is_seated_under_a_host: true) }
      room.host_player_id = "alice"
      room.remove_seat(list_of_seats[0], now)
      next_host = HandHostRoleToNextScreen.new(room, list_of_seats[0]).perform
      next_host.should eq(list_of_seats[1])
      room.host_player_id.should eq("bob")
      room.host_tenure.should eq(1)
    end

    it "skips a seat taken while nobody hosted and hands the role to the next seat taken under a host" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      owner = Seat.new("owner", memory_socket[0], now)
      stranger = Seat.new("stranger", memory_socket[0], now)
      friend = Seat.new("friend", memory_socket[0], now)
      room.add_seat(owner, is_seated_under_a_host: true)
      room.add_seat(stranger)
      room.add_seat(friend, is_seated_under_a_host: true)
      room.host_player_id = "owner"
      room.remove_seat(owner, now)
      HandHostRoleToNextScreen.new(room, owner).perform.should eq(friend)
      room.host_player_id.should eq("friend")
    end

    it "leaves the room hostless when every remaining seat was taken while nobody hosted" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      owner = Seat.new("owner", memory_socket[0], now)
      stranger = Seat.new("stranger", memory_socket[0], now)
      room.add_seat(owner, is_seated_under_a_host: true)
      room.add_seat(stranger)
      room.host_player_id = "owner"
      room.remove_seat(owner, now)
      HandHostRoleToNextScreen.new(room, owner).perform.should be_nil
      room.host_player_id.should eq("owner")
      room.host_tenure.should eq(0)
    end

    it "returns nil when the leaving seat was not the host" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      host = Seat.new("alice", memory_socket[0], now)
      guest = Seat.new("bob", memory_socket[0], now)
      room.add_seat(host, is_seated_under_a_host: true)
      room.add_seat(guest, is_seated_under_a_host: true)
      room.host_player_id = "alice"
      HandHostRoleToNextScreen.new(room, guest).perform.should be_nil
      room.host_player_id.should eq("alice")
    end

    it "returns nil when nobody else is seated" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      host = Seat.new("alice", memory_socket[0], now)
      room.add_seat(host, is_seated_under_a_host: true)
      room.host_player_id = "alice"
      room.remove_seat(host, now)
      HandHostRoleToNextScreen.new(room, host).perform.should be_nil
    end

    it "sends every phone back to the relay until its link to the new host reports in" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      host = Seat.new("alice", memory_socket[0], now)
      guest = Seat.new("bob", memory_socket[0], now)
      guest.connection_path = ConnectionPath::Direct
      room.add_seat(host, is_seated_under_a_host: true)
      room.add_seat(guest, is_seated_under_a_host: true)
      room.host_player_id = "alice"
      HandHostRoleToNextScreen.new(room, host).perform
      guest.connection_path.should eq(ConnectionPath::RelayOnly)
    end
  end
end

describe Registry do
  describe "host handoff" do
    it "gives the next phone the host role, the latest world and a new reopen token; no guest holds one" do
      registry = spec_registry
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("snapshot", body: %({"turn":7})), phones[0][0])
      registry.release(phones[0][0], started_at)
      registry.hand_host_roles_past_handoff_grace(started_at + GameLimits.new.host_handoff_grace)

      role = sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "role" }
      role.role.should eq("host")
      role.body.should eq(%({"turn":7}))
      role.reopen_token.should_not be_empty
      role.host_tenure.should eq(2)
      registry.reopen_token.valid?(role.reopen_token, code, "world-1").should be_true

      guest_envelopes = sent_envelopes(phones[2][1])
      guest_envelopes.none? { |envelope| !envelope.reopen_token.empty? }.should be_true
      changed = guest_envelopes.find! { |envelope| envelope.kind == "host_changed" }
      changed.host_player_id.should eq("guest0")
    end

    # Review 3 probe C (R3-m1): the owner drops, a stranger waits as a guest,
    # the owner reopens and hosts, then the owner's phone blinks.
    it "keeps the host role from a stranger who queued while the room was hostless when the owner's phone blinks" do
      registry = spec_registry
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1", body: %({"turn":3})), host)
      owner_welcome = sent_envelopes(host_io).first
      code = owner_welcome.code
      registry.release(host)
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)
      owner, owner_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: owner_welcome.reopen_token,
        seat_token: owner_welcome.seat_token), owner)
      reopened = sent_envelopes(owner_io).find! { |envelope| envelope.kind == "welcome" }
      reopened.role.should eq("host")
      registry.release(owner)

      sent_envelopes(stranger_io).none? { |envelope| envelope.kind == "role" }.should be_true
      sent_envelopes(stranger_io).none? { |envelope| envelope.role == "host" || !envelope.reopen_token.empty? }.should be_true

      back, back_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: reopened.seat_token), back)
      sent_envelopes(back_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("host")
    end

    it "lets the new host's snapshots through and drops the old role's" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      _code, phones = open_room_with_guests(registry, 2)
      registry.release(phones[0][0])
      registry.handle(Envelope.new("snapshot", body: %({"turn":8})), phones[2][0])
      registry.handle(Envelope.new("snapshot", body: %({"turn":9})), phones[1][0])
      snapshots = sent_envelopes(phones[2][1]).select { |envelope| envelope.kind == "snapshot" }
      snapshots.map(&.body).should eq([%({"turn":9})])
    end
  end

  describe "#hand_host_roles_past_handoff_grace" do
    it "holds the host role inside the grace, and the host that reloads with its tokens is welcomed back as host with no host_changed" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 8))
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 1)
      host_welcome = sent_envelopes(phones[0][1]).first
      registry.release(phones[0][0], started_at)

      registry.hand_host_roles_past_handoff_grace(started_at + 7.seconds)
      guest_kinds = sent_kinds(phones[1][1])
      guest_kinds.should_not contain("role")
      guest_kinds.should_not contain("host_changed")
      guest_kinds.should_not contain("peer_left")

      # The host page reloads and sends what sample_game.js sends: an open
      # with the code, its reopen token and its seat token.
      reloaded, reloaded_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), reloaded, started_at + 7.seconds)
      welcome = sent_envelopes(reloaded_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("host")
      welcome.host_player_id.should eq("host")
      welcome.seat_proven?.should be_true
      welcome.reopen_token.should_not be_empty

      registry.hand_host_roles_past_handoff_grace(started_at + 30.seconds)
      guest_kinds = sent_kinds(phones[1][1])
      guest_kinds.should_not contain("role")
      guest_kinds.should_not contain("host_changed")
      guest_kinds.should_not contain("peer_left")
    end

    it "welcomes the host back as host when it rejoins inside the grace with its seat token only" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 8))
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 1)
      host_welcome = sent_envelopes(phones[0][1]).first
      registry.release(phones[0][0], started_at)
      back, back_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: host_welcome.seat_token), back, started_at + 3.seconds)
      sent_envelopes(back_io).find! { |envelope| envelope.kind == "welcome" }.role.should eq("host")
      sent_kinds(phones[1][1]).should_not contain("host_changed")
    end

    it "seats a guest who rejoins inside the grace as a guest, and keeps the role for the host" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 8))
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("snapshot", body: %({"turn":4})), phones[0][0])
      guest_token = sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "welcome" }.seat_token
      registry.release(phones[0][0], started_at)
      guest_again, guest_again_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: guest_token), guest_again, started_at + 2.seconds)
      welcome = sent_envelopes(guest_again_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("guest")
      welcome.reopen_token.should be_empty
      welcome.host_player_id.should eq("host")
      welcome.body.should eq(%({"turn":4}))
      sent_kinds(guest_again_io).should_not contain("host_changed")
    end

    it "hands the role on once the grace has passed, telling each other phone once" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 8))
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 2)
      registry.release(phones[0][0], started_at)

      registry.hand_host_roles_past_handoff_grace(started_at + 9.seconds)
      registry.hand_host_roles_past_handoff_grace(started_at + 20.seconds)
      role = sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "role" }
      role.role.should eq("host")
      registry.reopen_token.valid?(role.reopen_token, code, "world-1").should be_true
      list_of_news = sent_envelopes(phones[2][1])
      list_of_changes = list_of_news.select { |envelope| envelope.kind == "host_changed" }
      list_of_changes.size.should eq(1)
      list_of_changes.first.host_player_id.should eq("guest0")
      list_of_news.count { |envelope| envelope.kind == "peer_left" && envelope.player_id == "host" }.should eq(1)
    end

    it "hands the role on the moment the host leaves when the grace is 0" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      _code, phones = open_room_with_guests(registry, 2)
      registry.release(phones[0][0])
      sent_envelopes(phones[1][1]).find! { |envelope| envelope.kind == "role" }.role.should eq("host")
      sent_kinds(phones[2][1]).count("host_changed").should eq(1)
      sent_kinds(phones[2][1]).count("peer_left").should eq(1)
    end
  end

  describe "#reissue_reopen_tokens" do
    it "hands the connected host a fresh token every reissue interval, and no guest" do
      registry = spec_registry(GameLimits.new(reopen_token_reissue_minutes: 60))
      started_at = Time.instant
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host, started_at)
      code = sent_envelopes(host_io).first.code
      guest, guest_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest"), guest, started_at)

      registry.reissue_reopen_tokens(started_at + 59.minutes)
      sent_kinds(host_io).count("reopen_token").should eq(0)
      registry.reissue_reopen_tokens(started_at + 60.minutes)
      reissued = sent_envelopes(host_io).select { |envelope| envelope.kind == "reopen_token" }
      reissued.size.should eq(1)
      registry.reopen_token.valid?(reissued.first.reopen_token, code, "world-1").should be_true
      sent_kinds(guest_io).includes?("reopen_token").should be_false
    end

    # The CI soak looks for this line in the relay's log to prove the hourly
    # reissue fired inside the run.
    it "logs each reissue at info, naming the room" do
      registry = spec_registry(GameLimits.new(reopen_token_reissue_minutes: 60))
      started_at = Time.instant
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host, started_at)
      code = sent_envelopes(host_io).first.code
      Log.capture("amber_game_kit.relay.registry") do |logs|
        registry.reissue_reopen_tokens(started_at + 60.minutes)
        logs.check(:info, "reissued the reopen token of room #{code} to its host")
      end
    end
  end
end

describe GameLimits do
  describe "#host_handoff_grace" do
    it "is 8 seconds unless the game_limits section sets host_handoff_grace_seconds" do
      GameLimits.new.host_handoff_grace.should eq(8.seconds)
      GameLimits.from_yaml("host_handoff_grace_seconds: 3").host_handoff_grace.should eq(3.seconds)
    end
  end
end

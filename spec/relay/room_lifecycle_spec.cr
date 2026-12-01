require "./spec_helper"

include AmberGameKit::Relay

describe Registry do
  describe "open" do
    it "opens a room under a fresh code with the opener as host and a reopen token" do
      registry = spec_registry
      socket, io = memory_socket
      registry.handle(Envelope.new("open", player_id: "alice", world_identifier: "world-1", body: "{}"), socket)
      welcome = sent_envelopes(io).first
      welcome.kind.should eq("welcome")
      welcome.role.should eq("host")
      welcome.code.size.should eq(Registry::CODE_LENGTH)
      welcome.world_identifier.should eq("world-1")
      welcome.reopen_token.should_not be_empty
      welcome.seat_token.should_not be_empty
      registry.room_count.should eq(1)
    end

    it "refuses an open with no world identifier" do
      registry = spec_registry
      socket, io = memory_socket
      registry.handle(Envelope.new("open", player_id: "alice"), socket)
      reply = sent_envelopes(io).first
      reply.kind.should eq("refused")
      reply.body.should eq(Registry::BAD_WORLD_IDENTIFIER)
      registry.room_count.should eq(0)
    end

    it "refuses a world larger than max_world_bytes" do
      registry = spec_registry(GameLimits.new(max_world_bytes: 10))
      socket, io = memory_socket
      registry.handle(Envelope.new("open", player_id: "alice", world_identifier: "w", body: "x" * 11), socket)
      sent_envelopes(io).first.body.should eq(Registry::WORLD_TOO_LARGE)
    end

    it "turns a room away once max_rooms_in_memory rooms are held" do
      registry = spec_registry(GameLimits.new(max_rooms_in_memory: 1))
      open_room_with_guests(registry, 0)
      socket, io = memory_socket
      registry.handle(Envelope.new("open", player_id: "bob", world_identifier: "world-2"), socket)
      reply = sent_envelopes(io).first
      reply.kind.should eq("full")
      reply.body.should eq(Registry::EVERY_TABLE_FULL)
    end
  end

  describe "join" do
    it "seats a guest, tells the host, and gives the guest no reopen token" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      guest_welcome = sent_envelopes(phones[1][1]).first
      guest_welcome.kind.should eq("welcome")
      guest_welcome.role.should eq("guest")
      guest_welcome.reopen_token.should be_empty
      guest_welcome.seat_token.should_not be_empty
      guest_welcome.list_of_player_ids.should eq(["host", "guest0"])
      host_news = sent_envelopes(phones[0][1]).last
      host_news.kind.should eq("peer_joined")
      host_news.player_id.should eq("guest0")
      host_news.code.should eq(code)
    end

    it "answers no_room for a code with no room" do
      registry = spec_registry
      socket, io = memory_socket
      registry.handle(Envelope.new("join", "BCDF", "bob"), socket)
      sent_envelopes(io).first.kind.should eq("no_room")
    end

    it "turns a phone away from a full room" do
      registry = spec_registry(GameLimits.new(max_players_per_room: 2))
      code, _phones = open_room_with_guests(registry, 1)
      socket, io = memory_socket
      registry.handle(Envelope.new("join", code, "late"), socket)
      sent_envelopes(io).first.kind.should eq("full")
    end

    it "refuses a player id that is not short and plain" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0)
      socket, io = memory_socket
      registry.handle(Envelope.new("join", code, "Not Plain!"), socket)
      sent_envelopes(io).first.body.should eq(Registry::BAD_PLAYER_ID)
    end
  end

  describe "#release" do
    it "tells the others a guest left" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.release(phones[2][0])
      left = sent_envelopes(phones[0][1]).last
      left.kind.should eq("peer_left")
      left.player_id.should eq("guest1")
      left.list_of_player_ids.should eq(["host", "guest0"])
    end
  end

  describe "#drop_rooms_past_grace_period" do
    it "keeps an empty room through its grace period and lets it go after" do
      registry = spec_registry(GameLimits.new(room_grace_period_minutes: 15))
      started_at = Time.instant
      host, _io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host, started_at)
      registry.release(host, started_at)
      registry.drop_rooms_past_grace_period(started_at + 14.minutes)
      registry.room_count.should eq(1)
      registry.drop_rooms_past_grace_period(started_at + 15.minutes)
      registry.room_count.should eq(0)
    end

    it "never drops a room while a phone is seated" do
      registry = spec_registry
      started_at = Time.instant
      host, _io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host, started_at)
      registry.drop_rooms_past_grace_period(started_at + 10.hours)
      registry.room_count.should eq(1)
    end

    it "restarts the grace period when a phone comes back" do
      registry = spec_registry
      started_at = Time.instant
      host, io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host, started_at)
      welcome = sent_envelopes(io).first
      registry.release(host, started_at)
      back, _back_io = memory_socket
      registry.handle(Envelope.new("join", welcome.code, "host", seat_token: welcome.seat_token), back, started_at + 10.minutes)
      registry.release(back, started_at + 10.minutes)
      registry.drop_rooms_past_grace_period(started_at + 20.minutes)
      registry.room_count.should eq(1)
      registry.drop_rooms_past_grace_period(started_at + 25.minutes)
      registry.room_count.should eq(0)
    end
  end

  describe "#handle" do
    # A token-proven reopen after a restart remembers the players its save
    # names (review 4, R4-m1).
    context "with an open that reopens a room and names the players its save holds" do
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
  end
end

describe Room do
  describe "#past_grace_period?" do
    it "is false while anyone is seated" do
      now = Time.instant
      room = Room.new("BCDF", "world-1", now)
      socket, _io = memory_socket
      room.add_seat(Seat.new("alice", socket, now))
      room.past_grace_period?(1.minute, now + 1.hour).should be_false
    end
  end
end

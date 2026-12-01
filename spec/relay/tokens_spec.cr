require "./spec_helper"

include AmberGameKit::Relay

describe ReopenToken do
  issuer = ReopenToken.new(SPEC_SECRET_KEY_BASE)
  now = Time.utc

  it "verifies for its code and world until it expires" do
    token = issuer.issue("BCDF", "world-1", now + 12.hours)
    issuer.valid?(token, "BCDF", "world-1", now).should be_true
    issuer.valid?(token, "BCDF", "world-1", now + 12.hours).should be_false
  end

  it "fails for another code, another world, a changed expiry, a changed signature or another secret" do
    token = issuer.issue("BCDF", "world-1", now + 1.hour)
    expiry, _, signature = token.partition('.')
    issuer.valid?(token, "BCDG", "world-1", now).should be_false
    issuer.valid?(token, "BCDF", "world-2", now).should be_false
    issuer.valid?("#{expiry.to_i64 + 3600}.#{signature}", "BCDF", "world-1", now).should be_false
    issuer.valid?("#{expiry}.#{signature.tr("0123456789abcdef", "123456789abcdef0")}", "BCDF", "world-1", now).should be_false
    ReopenToken.new("another-secret").valid?(token, "BCDF", "world-1", now).should be_false
    issuer.valid?("garbage", "BCDF", "world-1", now).should be_false
  end

  it "issues nothing without a secret" do
    ReopenToken.new("").issue("BCDF", "world-1", now + 1.hour).should be_empty
  end
end

describe SeatToken do
  issuer = SeatToken.new(SPEC_SECRET_KEY_BASE)
  now = Time.utc

  it "is bound to the room code, the world and the player" do
    token = issuer.issue("BCDF", "world-1", "alice", now + 1.hour)
    issuer.valid?(token, "BCDF", "world-1", "alice", now).should be_true
    issuer.valid?(token, "BCDF", "world-1", "bob", now).should be_false
    issuer.valid?(token, "BCDF", "world-2", "alice", now).should be_false
    issuer.valid?(token, "BCDG", "world-1", "alice", now).should be_false
  end

  it "expires and refuses tampering" do
    token = issuer.issue("BCDF", "world-1", "alice", now + 1.hour)
    issuer.valid?(token, "BCDF", "world-1", "alice", now + 2.hours).should be_false
    expiry, _, signature = token.partition('.')
    issuer.valid?("#{expiry.to_i64 + 1}.#{signature}", "BCDF", "world-1", "alice", now).should be_false
  end

  it "keeps the fields apart, so shifting text between the code and the world signs differently" do
    token = issuer.issue("BCDF", "world-1", "alice", now + 1.hour)
    issuer.valid?(token, "BCD", "Fworld-1", "alice", now).should be_false
  end
end

describe Registry do
  describe "seat tokens" do
    it "gives a returning player's seat back only to the phone that shows its token" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      guest_welcome = sent_envelopes(phones[1][1]).first
      registry.release(phones[1][0])

      thief, thief_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0"), thief)
      sent_envelopes(thief_io).first.body.should eq(Registry::SEAT_TAKEN)

      back, back_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: guest_welcome.seat_token), back)
      welcome = sent_envelopes(back_io).first
      welcome.kind.should eq("welcome")
      welcome.seat_proven?.should be_true
      host_news = sent_envelopes(phones[0][1]).last
      host_news.kind.should eq("peer_joined")
      host_news.seat_proven?.should be_true
    end

    it "proves nothing after the world reopens under a new code; the new room issues the returning player a fresh token" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      seat_token = sent_envelopes(phones[1][1]).first.seat_token
      phones.each { |phone| registry.release(phone[0]) }

      # The room is let go and the host opens the world again with no reopen
      # token, so it gets a fresh code; the old seat token names the old code.
      registry.drop_rooms_past_grace_period(Time.instant + 1.hour)
      registry.room_count.should eq(0)
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host)
      new_code = sent_envelopes(host_io).first.code
      back, back_io = memory_socket
      registry.handle(Envelope.new("join", new_code, "guest0", seat_token: seat_token), back)
      welcome = sent_envelopes(back_io).first
      welcome.kind.should eq("welcome")
      welcome.seat_proven?.should be_false
      registry.seat_token.valid?(welcome.seat_token, new_code, "world-1", "guest0").should be_true
    end
  end

  describe "reopen" do
    it "reopens a room let go after its grace period under the same code" do
      registry = spec_registry
      host, host_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1"), host)
      welcome = sent_envelopes(host_io).first
      registry.release(host)
      registry.drop_rooms_past_grace_period(Time.instant + 1.hour)
      registry.room_count.should eq(0)

      again, again_io = memory_socket
      registry.handle(Envelope.new("open", welcome.code, "host", world_identifier: "world-1", reopen_token: welcome.reopen_token), again)
      reopened = sent_envelopes(again_io).first
      reopened.code.should eq(welcome.code)
      reopened.role.should eq("host")
    end

    it "joins as a guest when the room is open with the same world" do
      # Grace 0: the role moves to the guest the moment the host leaves.
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      code, phones = open_room_with_guests(registry, 1)
      reopen_token = sent_envelopes(phones[0][1]).first.reopen_token
      host_seat_token = sent_envelopes(phones[0][1]).first.seat_token
      registry.release(phones[0][0])
      again, again_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: reopen_token,
        seat_token: host_seat_token), again)
      welcome = sent_envelopes(again_io).first
      welcome.code.should eq(code)
      welcome.role.should eq("guest")
      welcome.reopen_token.should be_empty
    end

    it "opens a fresh code when the token is for another world, tampered or expired" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0, "world-1")
      other_world_token = registry.reopen_token.issue(code, "world-2", Time.utc + 1.hour)
      socket, io = memory_socket
      registry.handle(Envelope.new("open", code, "x", world_identifier: "world-2", reopen_token: other_world_token), socket)
      sent_envelopes(io).first.code.should_not eq(code)

      expired_code = "BBBB"
      expired = registry.reopen_token.issue(expired_code, "world-3", Time.utc - 1.second)
      late, late_io = memory_socket
      registry.handle(Envelope.new("open", expired_code, "y", world_identifier: "world-3", reopen_token: expired), late)
      sent_envelopes(late_io).first.code.should_not eq(expired_code)
    end
  end
end

require "./spec_helper"

# Issue #14: the relay reports the room's party_copy allowance in the host's
# welcome, so a page on a fresh pacer (a reload, a new tab, another device)
# paces its copies from the relay's own bucket.
private def party_copy_kind : AmberGameKit::Relay::MessageKind
  AmberGameKit::Relay::MessageKindSet.new(61_440)["party_copy"]
end

private def welcome_of(io : IO::Memory) : AmberGameKit::Relay::Envelope
  sent_envelopes(io).select { |envelope| envelope.kind == "welcome" }.last
end

describe AmberGameKit::Relay::KindAllowance do
  describe "#milliseconds_until_full" do
    it "answers 0 while full, the refill time of each spent message, and 0 again once refilled, spending nothing" do
      started_at = Time.instant
      allowance = AmberGameKit::Relay::KindAllowance.new(party_copy_kind, started_at)
      allowance.milliseconds_until_full(started_at).should eq 0_u32
      allowance.spend?(started_at).should be_true
      allowance.milliseconds_until_full(started_at).should eq 30_000_u32
      allowance.spend?(started_at).should be_true
      # The largest answer for party_copy: the whole burst spent.
      allowance.milliseconds_until_full(started_at).should eq 60_000_u32
      allowance.milliseconds_until_full(started_at + 10.seconds).should eq 50_000_u32
      allowance.milliseconds_until_full(started_at + 59_999.milliseconds).should eq 1_u32
      allowance.milliseconds_until_full(started_at + 60.seconds).should eq 0_u32
      # Asking spent nothing: the burst is there again a minute later.
      allowance.spend?(started_at + 60.seconds).should be_true
      allowance.spend?(started_at + 60.seconds).should be_true
      allowance.spend?(started_at + 60.seconds).should be_false
    end

    it "answers UInt32::MAX for a spent kind that never refills" do
      started_at = Time.instant
      copy_offer = AmberGameKit::Relay::MessageKindSet.new(61_440)["copy_offer"]
      allowance = AmberGameKit::Relay::KindAllowance.new(copy_offer, started_at)
      allowance.milliseconds_until_full(started_at).should eq 0_u32
      allowance.spend?(started_at).should be_true
      allowance.milliseconds_until_full(started_at + 1.hour).should eq UInt32::MAX
    end
  end
end

describe "the host's welcome" do
  # Review of PR #60, MAJOR 1: a full room (0) was left out, so it read as
  # an older relay and a page promoted through a welcome kept tookOverRoom's
  # worst case. Every host welcome carries the field, 0 included.
  it "names how long the room's party_copy allowance needs to be full again, 0 for a room that sent none, and nothing to a guest" do
    registry = spec_registry
    started_at = Time.instant
    first_tab = memory_socket
    registry.handle(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1"), first_tab[0], started_at)
    opened = welcome_of(first_tab[1])
    opened.party_copy_refill_ms.should eq 0_u32
    opened.to_json.should contain(%("party_copy_refill_ms":0))
    2.times { registry.handle(AmberGameKit::Relay::Envelope.new("party_copy", body: "{}"), first_tab[0], started_at) }
    # The host reloads: the old page closes its socket, and a fresh page reopens the room 10 s later.
    registry.release(first_tab[0], started_at + 9.seconds)
    reloaded = memory_socket
    registry.handle(AmberGameKit::Relay::Envelope.new("open", code: opened.code, player_id: "host", world_identifier: "world-1",
      reopen_token: opened.reopen_token, seat_token: opened.seat_token), reloaded[0], started_at + 10.seconds)
    reopened = welcome_of(reloaded[1])
    reopened.role.should eq "host"
    reopened.party_copy_refill_ms.should eq 50_000_u32
    reopened.to_json.should contain(%("party_copy_refill_ms":50000))
    guest = memory_socket
    registry.handle(AmberGameKit::Relay::Envelope.new("join", code: opened.code, player_id: "guest"), guest[0], started_at + 10.seconds)
    guest_welcome = welcome_of(guest[1])
    guest_welcome.role.should eq "guest"
    guest_welcome.party_copy_refill_ms.should be_nil
    guest_welcome.to_json.should_not contain("party_copy_refill_ms")
  end

  it "says 0 in the welcome of a host back after the allowance refilled in full, the most common room a promoted host finds" do
    registry = spec_registry
    started_at = Time.instant
    first_tab = memory_socket
    registry.handle(AmberGameKit::Relay::Envelope.new("open", player_id: "host", world_identifier: "world-1"), first_tab[0], started_at)
    opened = welcome_of(first_tab[1])
    2.times { registry.handle(AmberGameKit::Relay::Envelope.new("party_copy", body: "{}"), first_tab[0], started_at) }
    registry.release(first_tab[0], started_at + 1.second)
    reloaded = memory_socket
    # 60 s after the burst was spent: full again, at the edge.
    registry.handle(AmberGameKit::Relay::Envelope.new("open", code: opened.code, player_id: "host", world_identifier: "world-1",
      reopen_token: opened.reopen_token, seat_token: opened.seat_token), reloaded[0], started_at + 60.seconds)
    reopened = welcome_of(reloaded[1])
    reopened.role.should eq "host"
    reopened.party_copy_refill_ms.should eq 0_u32
    reopened.to_json.should contain(%("party_copy_refill_ms":0))
  end

  it "leaves the field out of every envelope but a host welcome" do
    AmberGameKit::Relay::Envelope.new("snapshot", body: "{}").to_json.should_not contain("party_copy_refill_ms")
    AmberGameKit::Relay::Envelope.new("welcome", role: "guest").to_json.should_not contain("party_copy_refill_ms")
  end

  it "reads a welcome without the field as nil, 0 as 0, and refuses a negative value" do
    AmberGameKit::Relay::Envelope.from_json(%({"kind":"welcome"})).party_copy_refill_ms.should be_nil
    AmberGameKit::Relay::Envelope.from_json(%({"kind":"welcome","party_copy_refill_ms":0})).party_copy_refill_ms.should eq 0_u32
    AmberGameKit::Relay::Envelope.from_json(%({"kind":"welcome","party_copy_refill_ms":4294967295})).party_copy_refill_ms.should eq UInt32::MAX
    expect_raises(JSON::SerializableError, /Couldn't parse \(UInt32 \| Nil\) from -1/) do
      AmberGameKit::Relay::Envelope.from_json(%({"kind":"welcome","party_copy_refill_ms":-1}))
    end
    expect_raises(JSON::SerializableError, /Couldn't parse \(UInt32 \| Nil\) from 4294967296/) do
      AmberGameKit::Relay::Envelope.from_json(%({"kind":"welcome","party_copy_refill_ms":4294967296}))
    end
  end
end

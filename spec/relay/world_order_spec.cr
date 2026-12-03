require "./spec_helper"

include AmberGameKit::Relay

private def last_of_kind(io : IO::Memory, kind : String) : Envelope
  sent_envelopes(io).reverse.find! { |envelope| envelope.kind == kind }
end

describe Envelope do
  describe "#world_order" do
    it "reads 0 from a message that names none" do
      Envelope.from_json(%({"kind":"snapshot","body":"{}"})).world_order.should eq(0)
    end

    it "reads the host's order from a snapshot" do
      Envelope.from_json(%({"kind":"snapshot","body":"{}","world_order":9007199254740993})).world_order.should eq(9_007_199_254_740_993_i64)
    end
  end
end

describe Registry do
  describe "world order" do
    it "passes a snapshot's world_order on to every screen the relay feeds" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("snapshot", body: %({"turn":1}), world_order: 12_i64), phones[0][0])
      phones[1..].each { |phone| last_of_kind(phone[1], "snapshot").world_order.should eq(12) }
    end

    it "carries no world_order on the kinds that are not worlds" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("position", body: "[1]", world_order: 5_i64), phones[1][0])
      last_of_kind(phones[0][1], "position").world_order.should eq(0)
    end

    it "keeps the order of the world the room was opened with" do
      registry = spec_registry
      host = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1", body: "{}", world_order: 3_i64), host[0])
      last_of_kind(host[1], "welcome").world_order.should eq(3)
    end

    it "welcomes a later guest with the latest world and its order" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      registry.handle(Envelope.new("snapshot", body: %({"turn":1}), world_order: 1_i64), phones[0][0])
      registry.handle(Envelope.new("snapshot", body: %({"turn":2}), world_order: 2_i64), phones[0][0])
      guest = memory_socket
      registry.handle(Envelope.new("join", code, "guest0"), guest[0])
      welcome = last_of_kind(guest[1], "welcome")
      welcome.body.should eq(%({"turn":2}))
      welcome.world_order.should eq(2)
    end

    it "hands a promoted host the latest world with its order" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("snapshot", body: %({"turn":8}), world_order: 8_i64), phones[0][0])
      registry.release(phones[0][0])
      role = last_of_kind(phones[1][1], "role")
      role.body.should eq(%({"turn":8}))
      role.world_order.should eq(8)
    end

    it "resends the latest world with its order to a guest that falls back to the relay" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0])
      registry.handle(Envelope.new("snapshot", body: %({"turn":5}), world_order: 5_i64), phones[0][0])
      registry.handle(Envelope.new("rtc_status", body: "websocket"), phones[1][0])
      fall_back = last_of_kind(phones[1][1], "snapshot")
      fall_back.body.should eq(%({"turn":5}))
      fall_back.world_order.should eq(5)
    end

    it "welcomes a watcher with the latest world's order" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      registry.handle(Envelope.new("snapshot", body: "{}", world_order: 21_i64), phones[0][0])
      tv = memory_socket
      registry.handle(Envelope.new("watch", code), tv[0])
      last_of_kind(tv[1], "welcome").world_order.should eq(21)
    end

    it "keeps the world and order a guest waiting in a hostless room has not been sent" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      code, phones = open_room_with_guests(registry, 0)
      registry.handle(Envelope.new("snapshot", body: "{}", world_order: 6_i64), phones[0][0])
      registry.release(phones[0][0])
      stranger = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger[0])
      welcome = last_of_kind(stranger[1], "welcome")
      welcome.body.should eq("")
      welcome.world_order.should eq(0)
    end
  end
end

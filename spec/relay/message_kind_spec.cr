require "./spec_helper"

include AmberGameKit::Relay

describe MessageKindSet do
  it "holds the kit's own kinds" do
    kind_set = MessageKindSet.new(24_576)
    kind_set.list_of_kind_names.should eq(MessageKindSet::LIST_OF_KIT_KIND_NAMES)
    kind_set["snapshot"].sender_role.should eq(SenderRole::Host)
    kind_set["party_copy"].sender_role.should eq(SenderRole::Host)
    kind_set["copy_report"].sender_role.should eq(SenderRole::Guest)
    kind_set["copy_offer"].sender_role.should eq(SenderRole::Guest)
    kind_set["copy_request"].sender_role.should eq(SenderRole::Host)
    kind_set["copy_request"].delivery.should eq(Delivery::ToAddressee)
  end

  it "sends snapshot and position only to the screens the relay feeds, watchers included" do
    kind_set = MessageKindSet.new(24_576)
    %w[snapshot position].each do |name|
      kind_set[name].delivery.should eq(Delivery::ToEveryoneElseTheRelayFeeds)
      kind_set[name].watcher_delivery.should eq(WatcherDelivery::LikeGuests)
    end
    (MessageKindSet::LIST_OF_KIT_KIND_NAMES - %w[snapshot position]).each do |name|
      kind_set[name].delivery.should_not eq(Delivery::ToEveryoneElseTheRelayFeeds)
      kind_set[name].watcher_delivery.should eq(WatcherDelivery::Skipped)
    end
  end

  it "gives a game kind no watcher delivery unless it asks for one" do
    MessageKind.new("emote", 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4).watcher_delivery.should eq(WatcherDelivery::Skipped)
  end

  it "keeps a kind's watcher delivery under an override" do
    overrides = {"snapshot" => MessageKindOverride.new(burst: 5)}
    MessageKindSet.new(1000, overrides: overrides)["snapshot"].watcher_delivery.should eq(WatcherDelivery::LikeGuests)
  end

  it "gives a copy_report room for a copy's stints, as much as a party copy has beside its world" do
    MessageKindSet.new(1000)["copy_report"].max_bytes.should eq(MessageKindSet::SAVE_ENVELOPE_ALLOWANCE_BYTES)
  end

  it "derives the party_copy and copy_offer limits from max_world_bytes in one place" do
    kind_set = MessageKindSet.new(10_000)
    kind_set.party_copy_max_bytes.should eq(MessageKindSet.party_copy_max_bytes(10_000))
    kind_set["copy_offer"].max_bytes.should eq(kind_set.party_copy_max_bytes)
    kind_set["snapshot"].max_bytes.should eq(10_000)
  end

  it "adds the game's kinds and refuses a name already taken" do
    game_kind = MessageKind.new("emote", 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4)
    MessageKindSet.new(1000, [game_kind])["emote"].should eq(game_kind)
    expect_raises(MessageKindSet::KindNameTaken) do
      MessageKindSet.new(1000, [MessageKind.new("snapshot", 64, SenderRole::Any, Delivery::ToHost, 1.0, 1)])
    end
  end

  it "refuses a game kind named for a control kind the relay handles itself" do
    %w[open join watch rtc_status rtc_open_time].each do |control_kind_name|
      expect_raises(MessageKindSet::KindNameTaken, /control kind/) do
        MessageKindSet.new(1000, [MessageKind.new(control_kind_name, 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4)])
      end
    end
  end

  it "takes the numbers game_limits overrides" do
    overrides = {"position" => MessageKindOverride.new(max_bytes: 300, burst: 5)}
    position = MessageKindSet.new(1000, overrides: overrides)["position"]
    position.max_bytes.should eq(300)
    position.burst.should eq(5)
    position.messages_per_second.should eq(20.0)
  end

  it "reads overrides from game_limits YAML" do
    game_limits = GameLimits.from_yaml("message_kind_overrides:\n  invite:\n    burst: 9\n")
    MessageKindSet.for_game(game_limits)["invite"].burst.should eq(9)
  end

  describe "#check_websocket_limit!" do
    it "refuses to boot when the WebSocket limit is under 2 x the party_copy limit + 4 KiB" do
      kind_set = MessageKindSet.new(24_576)
      needed = 2 * kind_set.party_copy_max_bytes + 4096
      kind_set.smallest_websocket_message_bytes.should eq(needed)
      expect_raises(SettingsRefused, /max_websocket_message_bytes/) do
        kind_set.check_websocket_limit!(needed - 1)
      end
      kind_set.check_websocket_limit!(needed).should eq(kind_set)
    end

    it "passes Amber's default limit for the default world size" do
      MessageKindSet.new(GameLimits.new.max_world_bytes).check_websocket_limit!(Amber::Configuration::ParamsConfig.new.max_websocket_message_bytes)
    end
  end
end

describe Registry do
  describe "message kinds" do
    it "drops a host-only kind sent by a guest" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("snapshot", body: "forged"), phones[1][0])
      registry.handle(Envelope.new("party_copy", body: "forged"), phones[1][0])
      sent_kinds(phones[2][1]).includes?("snapshot").should be_false
      sent_kinds(phones[2][1]).includes?("party_copy").should be_false
      sent_kinds(phones[0][1]).includes?("snapshot").should be_false
    end

    it "drops a guest-only kind sent by the host" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("copy_report", body: "{}"), phones[0][0])
      sent_kinds(phones[1][1]).includes?("copy_report").should be_false
    end

    it "sends a guest's action to the host only, named for the sender" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("action", body: "jump"), phones[1][0])
      action = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "action" }
      action.player_id.should eq("guest0")
      action.body.should eq("jump")
      sent_kinds(phones[2][1]).includes?("action").should be_false
    end

    it "drops a message over its kind's size" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("position", body: "x" * (MessageKindSet::MAX_POSITION_BYTES + 1)), phones[1][0])
      registry.handle(Envelope.new("position", body: "x" * MessageKindSet::MAX_POSITION_BYTES), phones[1][0])
      sent_kinds(phones[0][1]).count("position").should eq(1)
    end

    it "drops a kind the game never registered" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("emote", body: "wave"), phones[1][0])
      sent_kinds(phones[0][1]).includes?("emote").should be_false
    end

    it "forwards a game's own kind under its rules" do
      emote = MessageKind.new("emote", 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4)
      registry = spec_registry(list_of_game_kinds: [emote])
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("emote", body: "wave"), phones[1][0])
      sent_kinds(phones[0][1]).includes?("emote").should be_true
    end

    it "sends a game kind for the screens the relay feeds only to those, not to phones on a data channel" do
      relayed_positions = MessageKind.new("relayed_positions", 800, SenderRole::Host, Delivery::ToEveryoneElseTheRelayFeeds, 20.0, 40,
        watcher_delivery: WatcherDelivery::LikeGuests)
      registry = spec_registry(list_of_game_kinds: [relayed_positions])
      code, phones = open_room_with_guests(registry, 2)
      tv = memory_socket
      registry.handle(Envelope.new("watch", code), tv[0])
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0])
      registry.handle(Envelope.new("relayed_positions", body: "{}"), phones[0][0])
      sent_kinds(phones[1][1]).includes?("relayed_positions").should be_false
      sent_kinds(phones[2][1]).includes?("relayed_positions").should be_true
      sent_kinds(tv[1]).includes?("relayed_positions").should be_true
      sent_kinds(phones[0][1]).includes?("relayed_positions").should be_false
    end

    it "keeps a watcher on a data channel off a relay-fed game kind" do
      relayed_positions = MessageKind.new("relayed_positions", 800, SenderRole::Host, Delivery::ToEveryoneElseTheRelayFeeds, 20.0, 40,
        watcher_delivery: WatcherDelivery::LikeGuests)
      registry = spec_registry(list_of_game_kinds: [relayed_positions])
      code, phones = open_room_with_guests(registry, 0)
      tv = memory_socket
      registry.handle(Envelope.new("watch", code), tv[0])
      registry.handle(Envelope.new("rtc_status", body: "turn"), tv[0])
      registry.handle(Envelope.new("relayed_positions", body: "{}"), phones[0][0])
      sent_kinds(tv[1]).includes?("relayed_positions").should be_false
    end

    it "sends a game kind to everyone else, and to watchers only when it asks for them" do
      emote = MessageKind.new("emote", 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4)
      cheer = MessageKind.new("cheer", 64, SenderRole::Any, Delivery::ToEveryoneElse, 2.0, 4, watcher_delivery: WatcherDelivery::LikeGuests)
      registry = spec_registry(list_of_game_kinds: [emote, cheer])
      code, phones = open_room_with_guests(registry, 1)
      tv = memory_socket
      registry.handle(Envelope.new("watch", code), tv[0])
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0])
      registry.handle(Envelope.new("emote", body: "wave"), phones[0][0])
      registry.handle(Envelope.new("cheer", body: "yay"), phones[0][0])
      sent_kinds(phones[1][1]).count { |kind| kind.in?("emote", "cheer") }.should eq(2)
      sent_kinds(tv[1]).includes?("emote").should be_false
      sent_kinds(tv[1]).includes?("cheer").should be_true
    end

    it "stops sending snapshots to a phone on a working data channel" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0])
      registry.handle(Envelope.new("snapshot", body: "{}"), phones[0][0])
      sent_kinds(phones[1][1]).includes?("snapshot").should be_false
      sent_envelopes(phones[0][1]).last.kind.should eq("screen_path")
    end
  end

  describe "rtc_status allowance" do
    it "resends the world on at most 4 quick flips back to the relay, then 2 per second" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("snapshot", body: %({"turn":1})), phones[0][0])
      now = Time.instant
      10.times do |flip|
        registry.handle(Envelope.new("rtc_status", body: flip.even? ? "direct" : "websocket"), phones[1][0], now)
      end
      sent_kinds(phones[1][1]).count("snapshot").should eq(1 + 2)
      sent_kinds(phones[0][1]).count("screen_path").should eq(4)
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0], now + 1.second)
      sent_kinds(phones[0][1]).count("screen_path").should eq(5)
    end
  end

  describe "kind allowance" do
    it "drops a phone's messages past the kind's burst until it refills" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      now = Time.instant
      4.times { registry.handle(Envelope.new("invite", body: "{}"), phones[0][0], now) }
      sent_kinds(phones[1][1]).count("invite").should eq(3)
      registry.handle(Envelope.new("invite", body: "{}"), phones[0][0], now + 1.second)
      sent_kinds(phones[1][1]).count("invite").should eq(4)
    end

    it "lets a room send at most one party_copy per 30 s after its handoff spare" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      now = Time.instant
      3.times { registry.handle(Envelope.new("party_copy", body: "{}"), phones[0][0], now) }
      sent_kinds(phones[1][1]).count("party_copy").should eq(2)
      registry.handle(Envelope.new("party_copy", body: "{}"), phones[0][0], now + 29.seconds)
      sent_kinds(phones[1][1]).count("party_copy").should eq(2)
      registry.handle(Envelope.new("party_copy", body: "{}"), phones[0][0], now + 31.seconds)
      sent_kinds(phones[1][1]).count("party_copy").should eq(3)
    end

    it "takes one copy_offer per phone per room open" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      now = Time.instant
      registry.handle(Envelope.new("copy_offer", body: "{}"), phones[1][0], now)
      registry.handle(Envelope.new("copy_offer", body: "{}"), phones[1][0], now + 1.hour)
      registry.handle(Envelope.new("copy_offer", body: "{}"), phones[2][0], now)
      sent_envelopes(phones[0][1]).select { |envelope| envelope.kind == "copy_offer" }.map(&.player_id).should eq(["guest0", "guest1"])
    end
  end

  describe "copy_request" do
    it "passes the host's request to the one guest it names" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("copy_request", to_player_id: "guest1", body: %({"answer":"send"})), phones[0][0])
      request = sent_envelopes(phones[2][1]).find! { |envelope| envelope.kind == "copy_request" }
      request.player_id.should eq("host")
      request.body.should eq(%({"answer":"send"}))
      sent_kinds(phones[1][1]).includes?("copy_request").should be_false
    end

    it "drops a copy_request a guest sends" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      registry.handle(Envelope.new("copy_request", to_player_id: "guest1", body: %({"answer":"send"})), phones[1][0])
      registry.handle(Envelope.new("copy_request", to_player_id: "host", body: %({"answer":"send"})), phones[1][0])
      sent_kinds(phones[2][1]).includes?("copy_request").should be_false
      sent_kinds(phones[0][1]).includes?("copy_request").should be_false
    end
  end

  describe "direct_link_signal" do
    it "passes the host's offer to one guest and the guest's answer back to the host only" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 2)
      offer = DirectLinkSignal.new("offer", "sdp").to_json
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "guest0", body: offer), phones[0][0])
      sent_kinds(phones[1][1]).includes?("direct_link_signal").should be_true
      sent_kinds(phones[2][1]).includes?("direct_link_signal").should be_false
      answer = DirectLinkSignal.new("answer", "sdp").to_json
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "guest1", body: answer), phones[1][0])
      sent_kinds(phones[2][1]).includes?("direct_link_signal").should be_false
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "host", body: answer), phones[1][0])
      sent_kinds(phones[0][1]).includes?("direct_link_signal").should be_true
    end

    it "drops a body that is not a signal" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "guest0", body: %({"signal":"nonsense"})), phones[0][0])
      sent_kinds(phones[1][1]).includes?("direct_link_signal").should be_false
    end
  end

  describe "#judge_message_rate" do
    it "drops past the burst and closes a socket that keeps flooding" do
      registry = spec_registry(GameLimits.new(messages_per_second: 1, message_burst: 2, dropped_messages_before_close: 3))
      socket, _io = memory_socket
      now = Time.instant
      list_of_verdicts = Array.new(6) { registry.judge_message_rate(socket, now) }
      list_of_verdicts.should eq([MessageVerdict::Accepted, MessageVerdict::Accepted, MessageVerdict::Dropped,
                                  MessageVerdict::Dropped, MessageVerdict::Dropped, MessageVerdict::CloseSocket])
    end
  end
end

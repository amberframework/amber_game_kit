require "./spec_helper"

include AmberGameKit::Relay

private OFFER  = DirectLinkSignal.new("offer", "sdp").to_json
private ANSWER = DirectLinkSignal.new("answer", "sdp").to_json

# Sends `watch` for *code* from a fresh socket; returns the socket and its output.
private def watch_with_tv(registry : Registry, code : String) : {HTTP::WebSocket, IO::Memory}
  tv = memory_socket
  registry.handle(Envelope.new("watch", code), tv[0])
  tv
end

private def welcome_of(io : IO::Memory) : Envelope
  sent_envelopes(io).find! { |envelope| envelope.kind == "welcome" }
end

describe Registry do
  describe "watch" do
    it "welcomes a watcher with the latest world, its order, ICE servers and who hosts" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("snapshot", body: %({"turn":3}), world_order: 7_i64), phones[0][0])
      tv = watch_with_tv(registry, code.downcase)
      welcome = welcome_of(tv[1])
      welcome.role.should eq("watcher")
      welcome.code.should eq(code)
      welcome.body.should eq(%({"turn":3}))
      welcome.world_order.should eq(7)
      welcome.webrtc.should_not be_nil
      welcome.host_player_id.should eq("host")
      welcome.host_tenure.should eq(1)
      welcome.reopen_token.should eq("")
      welcome.seat_token.should eq("")
    end

    it "names the watcher itself, tv- and 12 hex digits, a new id per watch" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0)
      first_id = welcome_of(watch_with_tv(registry, code)[1]).player_id
      second_id = welcome_of(watch_with_tv(registry, code)[1]).player_id
      first_id.should match(/\Atv-[0-9a-f]{12}\z/)
      second_id.should match(/\Atv-[0-9a-f]{12}\z/)
      first_id.should_not eq(second_id)
    end

    it "tells the host watcher_joined, and watcher_left when the watcher goes" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      joined = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "watcher_joined" }
      joined.player_id.should eq(watcher_id)
      registry.release(tv[0])
      left = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "watcher_left" }
      left.player_id.should eq(watcher_id)
    end

    it "never counts a watcher as a player" do
      registry = spec_registry(GameLimits.new(max_players_per_room: 2))
      code, phones = open_room_with_guests(registry, 0)
      watch_with_tv(registry, code)
      watch_with_tv(registry, code)
      guest = memory_socket
      registry.handle(Envelope.new("join", code, "guest0"), guest[0])
      welcome = welcome_of(guest[1])
      welcome.list_of_player_ids.should eq(["host", "guest0"])
      registry.active_game_count.should eq(1)
      sent_kinds(phones[0][1]).count("watcher_joined").should eq(2)
    end

    it "tells a promoted host about every watcher, and every watcher about the new host" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      code, phones = open_room_with_guests(registry, 1)
      first_tv = watch_with_tv(registry, code)
      second_tv = watch_with_tv(registry, code)
      registry.release(phones[0][0])
      guest_envelopes = sent_envelopes(phones[1][1])
      guest_envelopes.find! { |envelope| envelope.kind == "role" }.role.should eq("host")
      list_of_announced_ids = guest_envelopes.select { |envelope| envelope.kind == "watcher_joined" }.map(&.player_id)
      list_of_announced_ids.should eq([welcome_of(first_tv[1]).player_id, welcome_of(second_tv[1]).player_id])
      {first_tv, second_tv}.each do |tv|
        kinds = sent_kinds(tv[1])
        kinds.includes?("peer_left").should be_true
        sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "host_changed" }.host_player_id.should eq("guest0")
      end
    end

    it "tells watchers about a guest that joins" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("join", code, "guest0"), memory_socket[0])
      peer_joined = sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "peer_joined" }
      peer_joined.player_id.should eq("guest0")
      peer_joined.seat_proven?.should be_false
    end

    it "turns a watcher away past max_watchers_per_room with every_screen_taken" do
      registry = spec_registry(GameLimits.new(max_watchers_per_room: 2))
      code, phones = open_room_with_guests(registry, 0)
      2.times { watch_with_tv(registry, code) }
      third_tv = watch_with_tv(registry, code)
      full = sent_envelopes(third_tv[1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_SCREEN_TAKEN)
      sent_kinds(phones[0][1]).count("watcher_joined").should eq(2)
    end

    it "frees the slot of a watcher whose socket closed before its release" do
      registry = spec_registry(GameLimits.new(max_watchers_per_room: 1))
      code, phones = open_room_with_guests(registry, 0)
      first_tv = watch_with_tv(registry, code)
      first_tv[0].close
      second_tv = watch_with_tv(registry, code)
      welcome_of(second_tv[1]).role.should eq("watcher")
      sent_kinds(phones[0][1]).count("watcher_left").should eq(1)
    end

    it "admits a watcher to a room with no live socket only while a new game fits" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      quiet_code, quiet_phones = open_room_with_guests(registry, 0)
      registry.release(quiet_phones[0][0])
      open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, quiet_code)
      full = sent_envelopes(tv[1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_TABLE_FULL)

      roomy_registry = spec_registry(GameLimits.new(max_active_games: 2))
      roomy_code, roomy_phones = open_room_with_guests(roomy_registry, 0)
      roomy_registry.release(roomy_phones[0][0])
      open_room_with_guests(roomy_registry, 0)
      welcome = welcome_of(watch_with_tv(roomy_registry, roomy_code)[1])
      welcome.role.should eq("watcher")
      # Nobody hosts the quiet room, so the TV waits for a host's world.
      welcome.body.should eq("")
    end

    it "answers no_room for a code with no room, counted as a wrong code" do
      registry = spec_registry(GameLimits.new(max_wrong_join_codes_per_network_per_hour: 1))
      first_tv = watch_with_tv(registry, "ZZZZ")
      sent_envelopes(first_tv[1]).last.kind.should eq("no_room")
      second_tv = watch_with_tv(registry, "ZZZX")
      sent_envelopes(second_tv[1]).last.body.should eq(Registry::TOO_MANY_WRONG_CODES)
      # The code it already missed may be asked again, as a TV retrying does.
      sent_envelopes(watch_with_tv(registry, "ZZZZ")[1]).last.kind.should eq("no_room")
    end

    it "drops every game kind a watcher sends but its direct_link_signal to the host" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      %w[action position snapshot invite copy_report].each do |kind|
        registry.handle(Envelope.new(kind, body: "{}"), tv[0])
      end
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "guest0", body: ANSWER), tv[0])
      registry.handle(Envelope.new("direct_link_signal", to_player_id: "host", body: ANSWER), tv[0])
      host_kinds = sent_kinds(phones[0][1])
      (host_kinds & %w[action position snapshot invite copy_report]).should be_empty
      signal = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "direct_link_signal" }
      signal.player_id.should eq(watcher_id)
      signal.to_player_id.should eq("host")
      host_kinds.count("direct_link_signal").should eq(1)
      sent_kinds(phones[1][1]).includes?("direct_link_signal").should be_false
    end

    it "carries the host's direct_link_signal to the watcher it names" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      registry.handle(Envelope.new("direct_link_signal", to_player_id: watcher_id, body: OFFER), phones[0][0])
      offer = sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "direct_link_signal" }
      offer.player_id.should eq("host")
    end

    it "feeds a watcher snapshots and positions, and skips the kinds watchers do not get" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("snapshot", body: "{}"), phones[0][0])
      registry.handle(Envelope.new("position", body: "[1]"), phones[1][0])
      registry.handle(Envelope.new("invite", body: "{}"), phones[0][0])
      kinds = sent_kinds(tv[1])
      kinds.includes?("snapshot").should be_true
      kinds.includes?("position").should be_true
      kinds.includes?("invite").should be_false
    end

    it "stops relay snapshots to a watcher on a data channel and resends the world when it falls back" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      registry.handle(Envelope.new("rtc_status", body: "direct"), tv[0])
      screen_path = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "screen_path" }
      screen_path.player_id.should eq(watcher_id)
      screen_path.body.should eq("direct")
      registry.handle(Envelope.new("snapshot", body: %({"turn":2}), world_order: 4_i64), phones[0][0])
      sent_kinds(tv[1]).includes?("snapshot").should be_false
      registry.handle(Envelope.new("rtc_status", body: "websocket"), tv[0])
      fall_back = sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "snapshot" }
      fall_back.body.should eq(%({"turn":2}))
      fall_back.world_order.should eq(4)
    end

    it "counts a watcher's link open time for the path it reported" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("rtc_status", body: "turn"), tv[0])
      registry.handle(Envelope.new("rtc_open_time", body: %({"path":"turn","ms":420})), tv[0])
      registry.open_time_text.should contain("TURN links opened 1")
    end

    it "sends every watcher back to the relay when a new host takes over" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 0))
      code, phones = open_room_with_guests(registry, 1)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("rtc_status", body: "direct"), tv[0])
      registry.release(phones[0][0])
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(1)
      registry.screen_count_by_connection_path[ConnectionPath::Direct].should eq(0)
    end

    it "refuses a player id in the watcher namespace" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 0)
      joiner = memory_socket
      registry.handle(Envelope.new("join", code, "tv-0123456789ab"), joiner[0])
      refused = sent_envelopes(joiner[1]).last
      refused.kind.should eq("refused")
      refused.body.should eq(Registry::BAD_PLAYER_ID)
      opener = memory_socket
      registry.handle(Envelope.new("open", player_id: "tv-host", world_identifier: "world-1"), opener[0])
      sent_envelopes(opener[1]).last.body.should eq(Registry::BAD_PLAYER_ID)
    end

    it "counts watchers in the health line like guests" do
      registry = spec_registry
      code, _phones = open_room_with_guests(registry, 1)
      tv = watch_with_tv(registry, code)
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(2)
      registry.screen_count_by_listener_route[ListenerRoute::ProxiedRoute].should eq(3)
      registry.handle(Envelope.new("rtc_status", body: "direct"), tv[0])
      registry.screen_count_by_connection_path[ConnectionPath::Direct].should eq(1)
      registry.relay_only_screen_share.should eq(0.5)
      HealthSummary.new(registry, "sample_game").text.should contain("screens connected directly 1, through TURN 0, through the relay only 1")
    end

    it "tells every watcher no_room when the room is let go" do
      registry = spec_registry(GameLimits.new(room_grace_period_minutes: 0))
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.release(phones[0][0])
      registry.has_room?(code).should be_true
      registry.drop_rooms_past_grace_period
      registry.has_room?(code).should be_false
      sent_envelopes(tv[1]).last.kind.should eq("no_room")
      sent_envelopes(tv[1]).last.code.should eq(code)
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(0)
      registry.release(tv[0])
    end
  end
end

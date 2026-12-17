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

    it "counts a room only a TV watches as an active game under max_active_games" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      quiet_code, quiet_phones = open_room_with_guests(registry, 0)
      registry.release(quiet_phones[0][0])
      registry.active_game_count.should eq(0)
      welcome_of(watch_with_tv(registry, quiet_code)[1]).role.should eq("watcher")
      registry.active_game_count.should eq(1)
      opener = memory_socket
      registry.handle(Envelope.new("open", player_id: "bhost", world_identifier: "world-2", body: "{}"), opener[0])
      full = sent_envelopes(opener[1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_TABLE_FULL)
      late = memory_socket
      registry.handle(Envelope.new("join", quiet_code, "late"), late[0])
      welcome_of(late[1]).role.should eq("guest")
      registry.active_game_count.should eq(1)
    end

    it "sends a watcher back to the relay when a host arrives in a room that had none" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      host_welcome = welcome_of(phones[0][1])
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("rtc_status", body: "direct"), tv[0])
      registry.release(phones[0][0])
      returned, returned_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), returned)
      welcome_of(returned_io).role.should eq("host")
      registry.screen_count_by_connection_path[ConnectionPath::Direct].should eq(0)
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(1)
      registry.handle(Envelope.new("snapshot", body: %({"turn":5}), world_order: 9_i64), returned)
      relayed = sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "snapshot" }
      relayed.body.should eq(%({"turn":5}))
    end

    it "sends a guest back to the relay when its host returns on a new socket" do
      registry = spec_registry
      _code, phones = open_room_with_guests(registry, 1)
      host_welcome = welcome_of(phones[0][1])
      registry.handle(Envelope.new("rtc_status", body: "direct"), phones[1][0])
      reloaded, reloaded_io = memory_socket
      registry.handle(Envelope.new("open", host_welcome.code, "host", world_identifier: "world-1",
        reopen_token: host_welcome.reopen_token, seat_token: host_welcome.seat_token), reloaded)
      welcome_of(reloaded_io).role.should eq("host")
      registry.screen_count_by_connection_path[ConnectionPath::Direct].should eq(0)
      registry.handle(Envelope.new("snapshot", body: "{}"), reloaded)
      sent_kinds(phones[1][1]).includes?("snapshot").should be_true
    end

    it "keeps the watcher of a socket that asks to watch the same room again" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("watch", code), tv[0])
      list_of_welcomes = sent_envelopes(tv[1]).select { |envelope| envelope.kind == "welcome" }
      list_of_welcomes.size.should eq(2)
      list_of_welcomes[1].player_id.should eq(list_of_welcomes[0].player_id)
      host_kinds = sent_kinds(phones[0][1])
      host_kinds.count("watcher_joined").should eq(1)
      host_kinds.should_not contain("watcher_left")
    end

    it "gives the world to a TV that watches while the host role is held, and tells the returning host" do
      registry = spec_registry(GameLimits.new(host_handoff_grace_seconds: 8))
      started_at = Time.instant
      code, phones = open_room_with_guests(registry, 1)
      host_welcome = welcome_of(phones[0][1])
      registry.handle(Envelope.new("snapshot", body: %({"turn":4}), world_order: 3_i64), phones[0][0], started_at)
      registry.release(phones[0][0], started_at)
      tv = watch_with_tv(registry, code)
      welcome = welcome_of(tv[1])
      welcome.body.should eq(%({"turn":4}))
      welcome.world_order.should eq(3)
      welcome.host_player_id.should eq("host")
      sent_kinds(phones[1][1]).should_not contain("watcher_joined")
      sent_kinds(phones[0][1]).should_not contain("watcher_joined")
      returned, returned_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), returned, started_at + 2.seconds)
      welcome_of(returned_io).role.should eq("host")
      joined = sent_envelopes(returned_io).find! { |envelope| envelope.kind == "watcher_joined" }
      joined.player_id.should eq(welcome.player_id)
    end

    it "drops a guest's addressed message to a watcher, and carries the host's addressed game kind to it" do
      whisper = MessageKind.new("whisper", 64, SenderRole::Any, Delivery::ToAddressee, 20.0, 40)
      registry = spec_registry(list_of_game_kinds: [whisper])
      code, phones = open_room_with_guests(registry, 1)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      registry.handle(Envelope.new("direct_link_signal", to_player_id: watcher_id, body: OFFER), phones[1][0])
      registry.handle(Envelope.new("whisper", to_player_id: watcher_id, body: "psst"), phones[1][0])
      sent_kinds(tv[1]).should_not contain("direct_link_signal")
      sent_kinds(tv[1]).should_not contain("whisper")
      registry.handle(Envelope.new("whisper", to_player_id: watcher_id, body: "hello"), phones[0][0])
      heard = sent_envelopes(tv[1]).find! { |envelope| envelope.kind == "whisper" }
      heard.body.should eq("hello")
      heard.player_id.should eq("host")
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

  # kit#8 items 2 and 3: the active-game cap counts a room while it has a
  # live socket, and a TV-only room gives its slot back with the room.
  describe "the active-game cap" do
    it "admits a host back to a room whose only TV socket closed before its release, at the cap" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      code, phones = open_room_with_guests(registry, 0)
      host_welcome = welcome_of(phones[0][1])
      tv = watch_with_tv(registry, code)
      registry.release(phones[0][0])
      registry.active_game_count.should eq(1)
      tv[0].close
      # Closed but not released yet: the room holds no live socket.
      registry.active_game_count.should eq(0)
      returned, returned_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), returned)
      welcome_of(returned_io).role.should eq("host")
      registry.active_game_count.should eq(1)
    end

    it "admits a host back to a room whose only seat's socket closed before its release, at the cap" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      code, phones = open_room_with_guests(registry, 0)
      host_welcome = welcome_of(phones[0][1])
      phones[0][0].close
      registry.active_game_count.should eq(0)
      returned, returned_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), returned)
      welcome_of(returned_io).role.should eq("host")
      registry.active_game_count.should eq(1)
    end

    it "still turns the returning host away with every_table_full while another live game holds the cap" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      code, phones = open_room_with_guests(registry, 0)
      host_welcome = welcome_of(phones[0][1])
      tv = watch_with_tv(registry, code)
      registry.release(phones[0][0])
      tv[0].close
      open_room_with_guests(registry, 0, "world-2")
      registry.active_game_count.should eq(1)
      returned, returned_io = memory_socket
      registry.handle(Envelope.new("open", code, "host", world_identifier: "world-1", reopen_token: host_welcome.reopen_token,
        seat_token: host_welcome.seat_token), returned)
      full = sent_envelopes(returned_io).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_TABLE_FULL)
    end

    it "gives a TV-only room's active-game slot back once the room grace period ends, and not a moment before" do
      registry = spec_registry(GameLimits.new(max_active_games: 1, room_grace_period_minutes: 1))
      emptied_at = Time.instant
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.release(phones[0][0], emptied_at)
      registry.active_game_count.should eq(1)
      early_opener = memory_socket
      registry.handle(Envelope.new("open", player_id: "bhost", world_identifier: "world-2"), early_opener[0])
      sent_envelopes(early_opener[1]).last.body.should eq(Registry::EVERY_TABLE_FULL)

      registry.drop_rooms_past_grace_period(emptied_at + 59.seconds)
      registry.has_room?(code).should be_true
      registry.active_game_count.should eq(1)

      registry.drop_rooms_past_grace_period(emptied_at + 1.minute)
      registry.has_room?(code).should be_false
      sent_envelopes(tv[1]).last.kind.should eq("no_room")
      registry.active_game_count.should eq(0)
      opener = memory_socket
      registry.handle(Envelope.new("open", player_id: "bhost", world_identifier: "world-2"), opener[0])
      welcome_of(opener[1]).role.should eq("host")
      registry.active_game_count.should eq(1)
    end
  end

  # kit#8 item 4: `watch` checks the room before it frees the socket's old
  # seat or watch, so a refused watch leaves the socket where it was.
  describe "a refused watch" do
    it "keeps a guest's seat when the watched room's screens are all taken" do
      registry = spec_registry(GameLimits.new(max_watchers_per_room: 1))
      seated_code, seated_phones = open_room_with_guests(registry, 1)
      watched_code, _watched_phones = open_room_with_guests(registry, 0, "world-2")
      watch_with_tv(registry, watched_code)
      guest = seated_phones[1]
      registry.handle(Envelope.new("watch", watched_code), guest[0])
      full = sent_envelopes(guest[1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_SCREEN_TAKEN)
      sent_kinds(seated_phones[0][1]).should_not contain("peer_left")
      registry.handle(Envelope.new("action", body: "{}"), guest[0])
      action = sent_envelopes(seated_phones[0][1]).find! { |envelope| envelope.kind == "action" }
      action.player_id.should eq("guest0")
      action.code.should eq(seated_code)
    end

    it "keeps a TV's watch when the watched room would be one game past the cap" do
      registry = spec_registry(GameLimits.new(max_active_games: 2))
      quiet_code, quiet_phones = open_room_with_guests(registry, 0, "world-3")
      registry.release(quiet_phones[0][0])
      watched_code, watched_phones = open_room_with_guests(registry, 0)
      open_room_with_guests(registry, 0, "world-2")
      tv = watch_with_tv(registry, watched_code)
      registry.active_game_count.should eq(2)
      registry.handle(Envelope.new("watch", quiet_code), tv[0])
      full = sent_envelopes(tv[1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_TABLE_FULL)
      sent_kinds(watched_phones[0][1]).should_not contain("watcher_left")
      registry.handle(Envelope.new("snapshot", body: %({"turn":2}), world_order: 3_i64), watched_phones[0][0])
      sent_envelopes(tv[1]).last.body.should eq(%({"turn":2}))
      registry.active_game_count.should eq(2)
    end

    it "counts the socket's own game once: the last live socket of a game may watch a quiet room at the cap" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      quiet_code, quiet_phones = open_room_with_guests(registry, 0, "world-3")
      registry.release(quiet_phones[0][0])
      _code, phones = open_room_with_guests(registry, 0)
      registry.active_game_count.should eq(1)
      registry.handle(Envelope.new("watch", quiet_code), phones[0][0])
      welcome_of(phones[0][1]).role.should eq("host")
      sent_envelopes(phones[0][1]).last.role.should eq("watcher")
      registry.active_game_count.should eq(1)
    end

    it "turns a socket away at the cap when the game it leaves keeps another live socket" do
      registry = spec_registry(GameLimits.new(max_active_games: 1))
      quiet_code, quiet_phones = open_room_with_guests(registry, 0, "world-3")
      registry.release(quiet_phones[0][0])
      _code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("watch", quiet_code), phones[1][0])
      full = sent_envelopes(phones[1][1]).last
      full.kind.should eq("full")
      full.body.should eq(Registry::EVERY_TABLE_FULL)
      sent_kinds(phones[0][1]).should_not contain("peer_left")
      registry.active_game_count.should eq(1)
    end
  end

  describe "a socket is one screen" do
    it "frees a watcher's slot when its socket joins as a player" do
      registry = spec_registry(GameLimits.new(max_watchers_per_room: 1))
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      watcher_id = welcome_of(tv[1]).player_id
      registry.handle(Envelope.new("join", code, "late"), tv[0])
      left = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "watcher_left" }
      left.player_id.should eq(watcher_id)
      registry.handle(Envelope.new("action", body: "{}"), tv[0])
      action = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "action" }
      action.player_id.should eq("late")
      welcome_of(watch_with_tv(registry, code)[1]).role.should eq("watcher")
    end

    it "ends a watch when its socket opens a room" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 0)
      tv = watch_with_tv(registry, code)
      registry.handle(Envelope.new("open", player_id: "tvhost", world_identifier: "world-2"), tv[0])
      sent_kinds(phones[0][1]).should contain("watcher_left")
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(0)
    end

    it "frees a player's seat when its socket watches" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      registry.handle(Envelope.new("watch", code), phones[1][0])
      left = sent_envelopes(phones[0][1]).find! { |envelope| envelope.kind == "peer_left" }
      left.player_id.should eq("guest0")
      left.list_of_player_ids.should eq(["host"])
    end

    it "ends the watch of one room when its socket watches another" do
      registry = spec_registry
      first_code, first_phones = open_room_with_guests(registry, 0)
      second_code, second_phones = open_room_with_guests(registry, 0, "world-2")
      tv = watch_with_tv(registry, first_code)
      registry.handle(Envelope.new("watch", second_code), tv[0])
      sent_kinds(first_phones[0][1]).should contain("watcher_left")
      sent_kinds(second_phones[0][1]).should contain("watcher_joined")
      registry.screen_count_by_connection_path[ConnectionPath::RelayOnly].should eq(1)
    end
  end
end

require "../spec_helper"

private alias Mac = AmberGameKit::Mac

private MAC_ID = "m-0123456789abcdef0123"

# A guest room link seated in room BCDF with the phone's world.
private def seated_guest(game : FakeRoomGame, opener : Mac::FakeRelaySocketOpener) : Mac::RoomLink
  room_link = room_link_with(game, opener)
  room_link.join_room("BCDF", 0.0)
  opener.latest_socket.open_now
  room_link.advance(0.0)
  opener.latest_socket.receive(relay_text("welcome", code: "BCDF", role: "guest", world_identifier: "w-phone",
    body: world_body("phone-1"), seat_token: "1999999999.sig", list_of_player_ids: ["phone-1"], host_player_id: "phone-1")) # secret-scan-gate:allow (spec stand-in token)
  room_link.advance(16.0)
  room_link
end

# A host room link seated in room BCDF with its own world.
private def seated_host(game : FakeRoomGame, opener : Mac::FakeRelaySocketOpener) : Mac::RoomLink
  room_link = room_link_with(game, opener)
  room_link.host_room(0.0)
  opener.latest_socket.open_now
  room_link.advance(0.0)
  opener.latest_socket.receive(relay_text("welcome", code: "BCDF", role: "host", world_identifier: game.world_identifier,
    reopen_token: "1999999999.reopen", seat_token: "1999999999.seat", list_of_player_ids: [MAC_ID])) # secret-scan-gate:allow (spec stand-in token)
  room_link.advance(16.0)
  room_link
end

describe Mac::RoomLink do
  describe "#host_room" do
    it "sends open with the world, tokens and players on every open" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = room_link_with(game, opener)
      room_link.host_room(0.0)
      opener.latest_socket.open_now
      room_link.advance(0.0)
      hello = opener.latest_socket.list_of_sent_envelopes.first
      hello.kind.should eq "open"
      hello.player_id.should eq MAC_ID
      hello.world_identifier.should eq "w-mac-world"
      hello.body.should eq game.world_json
      hello.list_of_player_ids.should eq [MAC_ID]
      hello.world_order.should eq 0
    end

    it "takes the welcome's code and tokens, writes them, and sends its world" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_host(game, opener)
      room_link.role.host?.should be_true
      room_link.code.should eq "BCDF"
      room_link.reopen_token.should eq "1999999999.reopen"
      room_link.relay_tokens.hosted_room.try(&.code).should eq "BCDF"
      opener.latest_socket.list_of_sent_envelopes.map(&.kind).should eq ["open", "snapshot"]
      room_link.envelopes_refused_by_kind.should be_empty
    end

    it "answers a guest's action and sends a snapshot and party copy when a peer joins" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_host(game, opener)
      socket = opener.latest_socket
      socket.receive(relay_text("peer_joined", player_id: "phone-1"))
      socket.receive(relay_text("action", player_id: "phone-1", body: %({"act":"move","x":1,"y":1})))
      room_link.advance(100.0)
      game.list_of_applied_actions.should eq ["phone-1:move"]
      socket.list_of_sent_envelopes.map(&.kind).should eq ["open", "snapshot", "snapshot", "party_copy"]
      room_link.list_of_seated_player_identifiers.should eq [MAC_ID, "phone-1"]
    end

    it "parks a player its world holds when the welcome names only this Mac" do
      game = FakeRoomGame.new(list_of_players_in_world: [MAC_ID, "p-old"])
      opener = Mac::FakeRelaySocketOpener.new
      seated_host(game, opener)
      game.list_of_parked.should eq [["p-old"]]
    end

    it "parks a player who left" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_host(game, opener)
      opener.latest_socket.receive(relay_text("peer_left", player_id: "phone-1"))
      room_link.advance(100.0)
      game.list_of_parked.should eq [["phone-1"]]
    end
  end

  describe "#join_room" do
    it "sends join, takes the welcome's world as its first snapshot, and owes no refusals" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.list_of_sent_envelopes.first.kind.should eq "join"
      room_link.role.guest?.should be_true
      room_link.world_identifier.should eq "w-phone"
      room_link.snapshots_received.should eq 1
      game.world_json.should eq world_body("phone-1")
      room_link.relay_tokens.guest_seat_by_code["BCDF"].seat_token.should eq "1999999999.sig"
    end

    it "adopts the room's world from the role body when promoted" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone",
        body: world_body("phone-1", MAC_ID), reopen_token: "1999999999.new", list_of_player_ids: [] of String)) # secret-scan-gate:allow (spec stand-in token)
      room_link.advance(100.0)
      room_link.role.host?.should be_true
      room_link.adoption_outcome.should eq AmberGameKit::Bridge::AdoptionOutcome::FromRoomWorldOnly
      game.world_identifier.should eq "w-phone"
      game.list_of_parked.should eq [["phone-1"]]
      opener.latest_socket.list_of_sent_envelopes.map(&.kind).should contain "snapshot"
    end

    it "adopts from its latest snapshot when the role carries no body" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone"))
      room_link.advance(100.0)
      game.world_json.should eq world_body("phone-1")
      room_link.adoption_outcome.should eq AmberGameKit::Bridge::AdoptionOutcome::FromRoomWorldOnly
    end

    it "parks a player the party copy's world holds when promoted with only this Mac seated" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      copy = AmberGameKit::Saves::SaveEnvelope.new("spec_game", 1, "BCDF", "w-phone", 9_i64,
        [] of AmberGameKit::Saves::HostingStint, 0_i64, world_body(MAC_ID, "p-old"))
      opener.latest_socket.receive(relay_text("party_copy", body: copy.to_json))
      opener.latest_socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone",
        list_of_player_ids: [MAC_ID]))
      room_link.advance(100.0)
      room_link.adoption_outcome.should eq AmberGameKit::Bridge::AdoptionOutcome::FromPartyCopy
      game.list_of_parked.should eq [["p-old"]]
    end

    it "keeps a good party copy and adopts from it" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      copy = AmberGameKit::Saves::SaveEnvelope.new("spec_game", 1, "BCDF", "w-phone", 9_i64,
        [] of AmberGameKit::Saves::HostingStint, 0_i64, world_body("phone-1"))
      opener.latest_socket.receive(relay_text("party_copy", body: copy.to_json))
      opener.latest_socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone"))
      room_link.advance(100.0)
      room_link.party_copy.try(&.change_count).should eq 9
      room_link.adoption_outcome.should eq AmberGameKit::Bridge::AdoptionOutcome::FromPartyCopy
    end

    it "shows the relay's answers as status text" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = room_link_with(game, opener)
      room_link.join_room("BCDF", 0.0)
      opener.latest_socket.open_now
      room_link.advance(0.0)
      opener.latest_socket.receive(relay_text("no_room", code: "BCDF"))
      room_link.advance(16.0)
      room_link.status_text.should eq "No room BCDF; ask for a new invite"
      opener.latest_socket.receive(relay_text("full"))
      room_link.advance(32.0)
      room_link.status_text.should eq "That room is full"
      opener.latest_socket.receive(relay_text("refused", body: "wrong_code"))
      room_link.advance(48.0)
      room_link.status_text.should eq "The relay refused: wrong_code"
    end

    it "stops and holds no role after seat_moved" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.receive(relay_text("seat_moved", code: "BCDF"))
      room_link.advance(100.0)
      room_link.stopped?.should be_true
      room_link.role.none?.should be_true
      room_link.status_text.should eq "This game is open on another screen"
      room_link.relay_link.seat_moved?.should be_true
    end

    it "stops after a close with SEAT_MOVED_CLOSE_CODE that came with no text" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.close_from_relay(Mac::SEAT_MOVED_CLOSE_CODE)
      room_link.advance(100.0)
      room_link.stopped?.should be_true
      room_link.status_text.should eq "This game is open on another screen"
      room_link.advance(60_000.0)
      opener.list_of_sockets.size.should eq 1
    end
  end

  describe "party copies" do
    it "holds a second join's copy inside the room's allowance and sends it once the allowance refills" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_host(game, opener)
      socket = opener.latest_socket
      socket.receive(relay_text("peer_joined", player_id: "phone-1"))
      room_link.advance(100.0)
      socket.receive(relay_text("peer_joined", player_id: "phone-2"))
      room_link.advance(300.0)
      party_copy_count = -> { socket.list_of_sent_envelopes.count(&.kind.==("party_copy")) }
      party_copy_count.call.should eq 1
      room_link.party_copy_pacer.copy_waiting?.should be_true
      room_link.advance(100.0 + 29_000.0)
      party_copy_count.call.should eq 1
      room_link.advance(100.0 + 30_000.0 + 502.0)
      party_copy_count.call.should eq 2
      room_link.party_copy_pacer.copy_waiting?.should be_false
    end

    it "counts the room's allowance as spent after a promotion, so its first copies wait for the refill" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      socket = opener.latest_socket
      socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone",
        body: world_body("phone-1", MAC_ID), reopen_token: "1999999999.new", list_of_player_ids: [] of String)) # secret-scan-gate:allow (spec stand-in token)
      room_link.advance(1_000.0)
      socket.receive(relay_text("peer_joined", player_id: "phone-2"))
      room_link.advance(1_100.0)
      socket.list_of_sent_envelopes.map(&.kind).should_not contain "party_copy"
      room_link.party_copy_pacer.copy_waiting?.should be_true
      room_link.send_final_party_copy(1_200.0).should be_false
      room_link.advance(1_000.0 + 2 * 30_000.0 + 2.0)
      socket.list_of_sent_envelopes.count(&.kind.==("party_copy")).should eq 1
    end

    it "sends a final copy on quit from the reserve while others are seated" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_host(game, opener)
      room_link.send_final_party_copy(50.0).should be_false
      socket = opener.latest_socket
      socket.receive(relay_text("peer_joined", player_id: "phone-1"))
      room_link.advance(100.0)
      room_link.party_copy_pacer.copy_due?(200.0).should be_false
      room_link.send_final_party_copy(200.0).should be_true
      socket.list_of_sent_envelopes.count(&.kind.==("party_copy")).should eq 2
      room_link.send_final_party_copy(300.0).should be_false
    end
  end

  describe "#offer_guest_input" do
    it "sends at most every input_every_ms and again after input_keep_alive_ms" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      socket = opener.latest_socket
      room_link.offer_guest_input(%({"act":"move","x":0}), 100.0)
      room_link.offer_guest_input(%({"act":"move","x":1}), 150.0)
      room_link.advance(199.0)
      room_link.advance(200.0)
      room_link.offer_guest_input(%({"act":"move","x":1}), 900.0)
      room_link.offer_guest_input(%({"act":"move","x":1}), 1_200.0)
      list_of_bodies = socket.list_of_sent_envelopes.select(&.kind.==("action")).map(&.body)
      list_of_bodies.should eq [%({"act":"move","x":0}), %({"act":"move","x":1}), %({"act":"move","x":1})]
    end
  end

  describe "malformed data" do
    it "refuses every malformed body, keeps the link open and the world unchanged, then answers the next good envelope" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      socket = opener.latest_socket
      world_before = game.world_json
      wrong_digest = AmberGameKit::Saves::SaveEnvelope.new("spec_game", 1, "BCDF", "w-phone", 9_i64,
        [] of AmberGameKit::Saves::HostingStint, 0_i64, world_body("phone-1"), world_sha256: "0" * 64)
      socket.receive(relay_text("snapshot", body: "not json"))
      socket.receive(relay_text("snapshot", body: %({"players":1})))
      socket.receive(relay_text("welcome", code: "BCDF", role: "guest", world_identifier: "w-phone", body: "[1,2]"))
      socket.receive(relay_text("party_copy", body: "not json"))
      socket.receive(relay_text("party_copy", body: %({"world_identifier":"w-phone"})))
      socket.receive(relay_text("party_copy", body: wrong_digest.to_json))
      room_link.advance(100.0)
      game.raising_on_snapshot = true
      socket.receive(relay_text("snapshot", body: world_body("phone-1", "phone-2")))
      room_link.advance(116.0)
      game.raising_on_snapshot = false
      socket.receive(relay_text("role", code: "BCDF", role: "host", world_identifier: "w-phone", body: "{broken"))
      room_link.advance(132.0)
      socket.receive(relay_text("action", player_id: "phone-1", body: "not json"))
      socket.receive(relay_text("action", player_id: "phone-1", body: %({"act":"leave"})))
      room_link.advance(148.0)

      room_link.relay_link.open?.should be_true
      game.world_json.should eq world_before
      room_link.party_copy.should be_nil
      game.list_of_applied_actions.should be_empty
      room_link.envelopes_refused_by_kind.should eq({"snapshot" => 3, "welcome" => 1, "party_copy" => 3, "role" => 1, "action" => 2})

      socket.receive(relay_text("action", player_id: "phone-1", body: %({"act":"wave"})))
      room_link.advance(164.0)
      game.list_of_applied_actions.should eq ["phone-1:wave"]
    end

    it "counts kinds it does not answer apart from refusals" do
      game = FakeRoomGame.new
      opener = Mac::FakeRelaySocketOpener.new
      room_link = seated_guest(game, opener)
      opener.latest_socket.receive(relay_text("copy_request", body: "send"))
      room_link.advance(100.0)
      room_link.envelopes_unanswered_by_kind.should eq({"copy_request" => 1})
      room_link.envelopes_refused_by_kind.should be_empty
    end
  end
end

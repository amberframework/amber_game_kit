require "./spec_helper"

include AmberGameKit::Relay

# Opens a room of the attacker's own with *player_id* and *world_identifier*
# (both learned from a victim room's welcome) and returns the seat token its
# welcome carries.
def mint_seat_token_in_own_room(registry : Registry, player_id : String, world_identifier : String) : String
  minting, minting_io = memory_socket
  registry.handle(Envelope.new("open", player_id: player_id, world_identifier: world_identifier), minting)
  sent_envelopes(minting_io).find! { |envelope| envelope.kind == "welcome" }.seat_token
end

# Review 3 (R3-1): a seat token is bound to the room code, so a token minted
# in another room with the same world and player proves nothing here.
describe Registry do
  describe "a seat token minted in another room" do
    it "proves nothing in a hostless room: the stranger following the review's steps gets no host role, world or reopen token" do
      registry = spec_registry
      owner, owner_io = memory_socket
      registry.handle(Envelope.new("open", player_id: "host", world_identifier: "world-1", body: %({"turn":3})), owner)
      owner_welcome = sent_envelopes(owner_io).first
      code = owner_welcome.code
      registry.release(owner)

      # Step 1: join by code and read the host's id and the world id from the welcome.
      stranger, stranger_io = memory_socket
      registry.handle(Envelope.new("join", code, "stranger"), stranger)
      learned = sent_envelopes(stranger_io).find! { |envelope| envelope.kind == "welcome" }
      learned.host_player_id.should eq("host")
      learned.world_identifier.should eq("world-1")

      # Step 2: open a room of its own as that player in that world.
      minted = mint_seat_token_in_own_room(registry, learned.host_player_id, learned.world_identifier)
      minted.should_not be_empty

      # Step 3: join the victim room as the owner with the minted token.
      attacker, attacker_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: minted), attacker)
      list_of_answers = sent_envelopes(attacker_io)
      list_of_answers.none? { |envelope| envelope.role == "host" }.should be_true
      list_of_answers.none? { |envelope| !envelope.reopen_token.empty? }.should be_true
      list_of_answers.none? { |envelope| envelope.body == %({"turn":3}) }.should be_true
      list_of_answers.first.body.should eq(Registry::SEAT_TAKEN)
      sent_envelopes(stranger_io).none? { |envelope| envelope.role == "host" || !envelope.reopen_token.empty? }.should be_true

      # The real owner's own token still gives the host role and the world back.
      back, back_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: owner_welcome.seat_token), back)
      welcome = sent_envelopes(back_io).find! { |envelope| envelope.kind == "welcome" }
      welcome.role.should eq("host")
      welcome.seat_proven?.should be_true
      welcome.body.should eq(%({"turn":3}))
      welcome.reopen_token.should_not be_empty
    end

    it "proves nothing for a live host's id: the connected host keeps its seat and its snapshots still reach the room" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      minted = mint_seat_token_in_own_room(registry, "host", "world-1")

      attacker, attacker_io = memory_socket
      registry.handle(Envelope.new("join", code, "host", seat_token: minted), attacker)
      list_of_answers = sent_envelopes(attacker_io)
      list_of_answers.first.body.should eq(Registry::SEAT_TAKEN)
      list_of_answers.none? { |envelope| envelope.role == "host" || !envelope.reopen_token.empty? }.should be_true

      registry.handle(Envelope.new("snapshot", body: %({"turn":8})), phones[0][0])
      sent_envelopes(phones[1][1]).any? { |envelope| envelope.kind == "snapshot" && envelope.body == %({"turn":8}) }.should be_true
    end

    it "proves nothing for a guest's id, connected or gone, and the host never hears seat_proven for it" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      minted = mint_seat_token_in_own_room(registry, "guest0", "world-1")

      attacker, attacker_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: minted), attacker)
      sent_envelopes(attacker_io).first.body.should eq(Registry::SEAT_TAKEN)

      registry.release(phones[1][0])
      again, again_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: minted), again)
      sent_envelopes(again_io).first.body.should eq(Registry::SEAT_TAKEN)
      sent_envelopes(phones[0][1]).none? { |envelope| envelope.kind == "peer_joined" && envelope.seat_proven? }.should be_true
    end

    it "gives a guest its seat back with the token this room issued" do
      registry = spec_registry
      code, phones = open_room_with_guests(registry, 1)
      guest_token = sent_envelopes(phones[1][1]).first.seat_token
      registry.release(phones[1][0])
      back, back_io = memory_socket
      registry.handle(Envelope.new("join", code, "guest0", seat_token: guest_token), back)
      welcome = sent_envelopes(back_io).first
      welcome.kind.should eq("welcome")
      welcome.seat_proven?.should be_true
    end
  end

  describe "#handle" do
    # The same player sitting down on a new socket: the old socket is told
    # and closed (review 4, R4-m3).
    context "with a join by a seated player on a new socket" do
      it "tells the old socket seat_moved and closes it, and the new socket holds the seat" do
        registry = spec_registry
        code, phones = open_room_with_guests(registry, 1)
        first_tab, first_tab_io = phones[1]
        seat_token = sent_envelopes(first_tab_io).find! { |envelope| envelope.kind == "welcome" }.seat_token

        second_tab, second_tab_io = memory_socket
        registry.handle(Envelope.new("join", code, "guest0", seat_token: seat_token), second_tab)

        sent_envelopes(second_tab_io).find! { |envelope| envelope.kind == "welcome" }.seat_proven?.should be_true
        sent_envelopes(first_tab_io).last.kind.should eq("seat_moved")
        first_tab.closed?.should be_true
        close_code_sent(first_tab_io).should eq(Registry::SEAT_MOVED_CLOSE_CODE)
        second_tab.closed?.should be_false

        # The host's snapshot reaches the new tab only.
        kind_set = MessageKindSet.for_game(GameLimits.new, [] of MessageKind)
        kind_set["snapshot"]?.should_not be_nil
        registry.handle(Envelope.new("snapshot", code, body: %({"turn":1})), phones[0][0])
        sent_envelopes(second_tab_io).last.kind.should eq("snapshot")
      end

      it "keeps a socket open that sends its own join again" do
        registry = spec_registry
        code, phones = open_room_with_guests(registry, 1)
        guest, guest_io = phones[1]
        seat_token = sent_envelopes(guest_io).find! { |envelope| envelope.kind == "welcome" }.seat_token
        registry.handle(Envelope.new("join", code, "guest0", seat_token: seat_token), guest)
        guest.closed?.should be_false
        sent_kinds(guest_io).should_not contain("seat_moved")
      end
    end
  end
end

describe TokenExpiry do
  describe ".parse?" do
    it "lets seat and reopen tokens accept only plain digits before the dot" do
      now = Time.utc
      seat_issuer = SeatToken.new(SPEC_SECRET_KEY_BASE)
      reopen_issuer = ReopenToken.new(SPEC_SECRET_KEY_BASE)
      seat = seat_issuer.issue("BCDF", "world-1", "alice", now + 1.hour)
      reopen = reopen_issuer.issue("BCDF", "world-1", now + 1.hour)
      seat_issuer.valid?(seat, "BCDF", "world-1", "alice", now).should be_true
      reopen_issuer.valid?(reopen, "BCDF", "world-1", now).should be_true
      ["+", " ", "0"].each do |prefix|
        seat_issuer.valid?(prefix + seat, "BCDF", "world-1", "alice", now).should be_false
        reopen_issuer.valid?(prefix + reopen, "BCDF", "world-1", now).should be_false
      end
      seat_issuer.valid?(seat.sub('.', "_."), "BCDF", "world-1", "alice", now).should be_false
    end
  end
end

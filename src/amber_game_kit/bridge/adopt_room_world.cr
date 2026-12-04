module AmberGameKit::Bridge
  # The world, its history and how they were found, after a screen took over
  # its room's world.
  struct AdoptedWorld(W)
    getter world : W
    getter history : Saves::WorldHistory
    getter outcome : AdoptionOutcome

    def initialize(@world : W, @history : Saves::WorldHistory, @outcome : AdoptionOutcome)
    end
  end

  # When a screen is promoted to host (the relay's `role` message), then it
  # takes over the room's world. The world comes from the relay's latest
  # snapshot; the world id, change count and hosting stints from the party
  # copy when it is a readable copy of the same world (`LoadSave` checks
  # it), else the room's world id from 0 changes. Either way a new hosting
  # stint begins, so this screen's saves are copies of the room's world.
  #
  # The browser (`RulesHost#adopt_room_world`) and the Mac both adopt through
  # this one path. `perform` answers nil for an unreadable world id; an
  # unreadable world raises from `W.from_json`, and the caller records it.
  struct AdoptRoomWorld(W)
    def initialize(@game_identifier : String, @adoption : RoomWorldAdoption)
    end

    def perform : AdoptedWorld(W)?
      return nil unless world_identifier_readable?(@adoption.world_identifier)
      adopted_world = W.from_json(@adoption.world_json)
      adopted_history = Saves::WorldHistory.new(@adoption.world_identifier, 0_i64, [Saves::HostingStint.begin_at(0_i64)])
      outcome = AdoptionOutcome::FromRoomWorldOnly
      party_copy = @adoption.party_copy
      if party_copy && party_copy.world_identifier == @adoption.world_identifier
        loaded = Saves::LoadSave.new(party_copy.to_json, @game_identifier, W.save_format_migration).perform
        if envelope = loaded.envelope
          adopted_history = Saves::WorldHistory.continue_from(envelope)
          outcome = AdoptionOutcome::FromPartyCopy
        end
      end
      AdoptedWorld(W).new(adopted_world, adopted_history, outcome)
    end

    # The relay's world id shape: 1 to 64 letters, digits, '_' or '-'. Checked
    # by hand, since a Regex would link PCRE2 into every game's wasm.
    private def world_identifier_readable?(world_identifier : String) : Bool
      (1..64).includes?(world_identifier.bytesize) &&
        world_identifier.each_char.all? { |letter| letter.ascii_alphanumeric? || letter == '_' || letter == '-' }
    end
  end
end

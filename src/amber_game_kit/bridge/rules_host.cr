module AmberGameKit::Bridge
  # Everything the shared exports do, as plain methods: the live world and its
  # save history, the input buffer, the answer holder and the step result.
  # `export_rules` makes one per game and emits thin `fun`s over it, so specs
  # exercise the same code the page calls.
  #
  # *W* includes `AmberGameKit::Rules::World`, *A* is the action JSON type,
  # and *P* answers `P.place(index : Int32) : AmberGameKit::Movement::TileGrid`.
  #
  # Every method here sits under a wasm `fun`: an exception that escaped one
  # would trap the instance and end play on that phone. So each answers a
  # refusal for any error the game's code raises (its rules, its places, its
  # save migrations): 0 or `LoadOutcome::Refused` for a number, the game's
  # unreadable-action refusal for `apply`, `NO_ANSWER` ("null") for JSON, an
  # empty route, an unreadable comparison, and a step that stays put. Each
  # refusal also records the exception as `last_game_error`, which the
  # `<prefix>_last_error` export answers, so the cause is never lost.
  class RulesHost(W, A, P)
    # The JSON a string export answers when game code raised.
    NO_ANSWER = "null"
    # The longest frame `advance` passes on; a larger, negative or non-finite
    # elapsed time is clamped so game code never sees it.
    MAX_ELAPSED_MS = 1_000.0

    getter game_identifier : String
    getter input_buffer : InputBuffer
    getter answer_holder : AnswerHolder = AnswerHolder.new
    getter step_result : StepResult = StepResult.new
    getter world : W
    getter history : Saves::WorldHistory
    # The exception behind the most recent refusal; nil until one happens.
    getter last_game_error : GameError? = nil

    def initialize(@game_identifier : String, input_capacity : Int32 = InputBuffer::DEFAULT_CAPACITY)
      @input_buffer = InputBuffer.new(input_capacity)
      @world = W.new
      @history = Saves::WorldHistory.begin_new_world
    end

    def answer(text : String) : UInt8*
      answer_holder.answer(text)
    end

    # Records *error*, raised by game code under export *export_name*, as the
    # cause of the latest refusal.
    def note_game_error(export_name : String, error : Exception) : Nil
      @last_game_error = GameError.from_exception(export_name, error)
    end

    # The latest refusal's cause as JSON, or `NO_ANSWER` when nothing was refused.
    def last_error_json : String
      game_error = last_game_error
      game_error ? game_error.to_json : NO_ANSWER
    end

    def world_json : String
      world.to_json
    rescue error : Exception
      note_game_error("world_json", error)
      NO_ANSWER
    end

    # Replaces the world from plain world JSON (a snapshot); the history stays.
    def load_world(length : Int32) : Int32
      @world = W.from_json(input_buffer.text(length))
      1
    rescue error : Exception
      note_game_error("load_world", error)
      0
    end

    def new_world : Int32
      fresh_world = W.new
      @world = fresh_world
      @history = Saves::WorldHistory.begin_new_world
      1
    rescue error : Exception
      note_game_error("new_world", error)
      0
    end

    # Moves the world on by *elapsed_ms*, clamped to 0..`MAX_ELAPSED_MS` (0
    # for NaN or an infinity).
    def advance(elapsed_ms : Float64) : Int32
      world.advance(elapsed_ms.finite? ? elapsed_ms.clamp(0.0, MAX_ELAPSED_MS) : 0.0)
      1
    rescue error : Exception
      note_game_error("advance", error)
      0
    end

    def apply(length : Int32) : String
      action = A.from_json(input_buffer.text(length))
      result = world.apply(action)
      @history = history.after_one_change if result.accepted?
      result.to_json
    rescue error : Exception
      note_game_error("apply", error)
      refusal_for_an_unreadable_action
    end

    # The world in a `SaveEnvelope`; the input buffer holds the room code.
    def save_json(length : Int32) : String
      Saves::SaveEnvelope.new(game_identifier, W.save_format_migration.current_version, input_buffer.text(length),
        history.world_identifier, history.change_count, history.list_of_hosting_stints, Time.utc.to_unix_ms, world.to_json).to_json
    rescue error : Exception
      note_game_error("save_json", error)
      NO_ANSWER
    end

    # Loads a save from the input buffer, running format migrations; this
    # phone becomes the host, so a new hosting stint begins.
    def load_save(length : Int32) : Saves::LoadOutcome
      result = Saves::LoadSave.new(input_buffer.text(length), game_identifier, W.save_format_migration).perform
      envelope = result.envelope
      return result.outcome unless envelope

      loaded_world = W.from_json(envelope.world_json)
      @world = loaded_world
      @history = Saves::WorldHistory.continue_from(envelope)
      Saves::LoadOutcome::Loaded
    rescue error : Exception
      note_game_error("load_save", error)
      Saves::LoadOutcome::Refused
    end

    # This phone was promoted to host (the relay's `role` message): it takes
    # over the room's world. The world comes from the relay's latest
    # snapshot; the world id, change count and hosting stints from the party
    # copy when it is a readable copy of the same world (`LoadSave` checks
    # it), else the room's world id from 0 changes. Either way a new hosting
    # stint begins, so this phone's saves are copies of the room's world.
    def adopt_room_world(length : Int32) : AdoptionOutcome
      adoption = RoomWorldAdoption.from_json(input_buffer.text(length))
      return AdoptionOutcome::Refused unless world_identifier_readable?(adoption.world_identifier)
      adopted_world = W.from_json(adoption.world_json)
      adopted_history = Saves::WorldHistory.new(adoption.world_identifier, 0_i64, [Saves::HostingStint.begin_at(0_i64)])
      outcome = AdoptionOutcome::FromRoomWorldOnly
      party_copy = adoption.party_copy
      if party_copy && party_copy.world_identifier == adoption.world_identifier
        loaded = Saves::LoadSave.new(party_copy.to_json, game_identifier, W.save_format_migration).perform
        if envelope = loaded.envelope
          adopted_history = Saves::WorldHistory.continue_from(envelope)
          outcome = AdoptionOutcome::FromPartyCopy
        end
      end
      @world = adopted_world
      @history = adopted_history
      outcome
    rescue error : Exception
      note_game_error("adopt_room_world", error)
      AdoptionOutcome::Refused
    end

    # Slides the feet along the walls of place *place_index*. When the place
    # or the numbers make game code raise, the feet stay where they were, on
    # column and row -1, with no doorway.
    def step(place_index : Int32, feet_x : Float64, feet_y : Float64, delta_x : Float64, delta_y : Float64) : StepResult
      grid = P.place(place_index)
      feet = Movement::SlideAlongWalls.new(grid, feet_x, feet_y, delta_x, delta_y).perform
      column = grid.column_at(feet.x)
      row = grid.row_at(feet.y)
      step_result.record(feet, column, row, grid.doorway_at(column, row))
    rescue error : Exception
      note_game_error("step", error)
      step_result.record(Movement::Point.new(feet_x, feet_y), -1, -1, nil)
    end

    def route(place_index : Int32, feet_x : Float64, feet_y : Float64, goal_column : Int32, goal_row : Int32) : String
      Movement::FindRouteToTile.new(P.place(place_index), feet_x, feet_y, goal_column, goal_row).perform.to_json
    rescue error : Exception
      note_game_error("route", error)
      "[]"
    end

    def action_manifest : String
      W.action_set.manifest.to_json
    rescue error : Exception
      note_game_error("action_manifest", error)
      NO_ANSWER
    end

    def compare_copies(length : Int32) : String
      pair = CopyPair.from_json(input_buffer.text(length))
      CopyComparison.new(true, Saves::CompareCopies.new(pair.first_envelope, pair.second_envelope).perform).to_json
    rescue error : Exception
      note_game_error("compare_copies", error)
      CopyComparison.new(false, Saves::CopyRelation::DifferentWorld).to_json
    end

    # The relay's world id shape: 1 to 64 letters, digits, '_' or '-'. Checked
    # by hand, since a Regex would link PCRE2 into every game's wasm.
    private def world_identifier_readable?(world_identifier : String) : Bool
      (1..64).includes?(world_identifier.bytesize) &&
        world_identifier.each_char.all? { |letter| letter.ascii_alphanumeric? || letter == '_' || letter == '-' }
    end

    # The game's own refusal for an action it could not read, or the kit's
    # plain one when the game's raises too.
    private def refusal_for_an_unreadable_action : String
      world.refusal_for_an_unreadable_action.to_json
    rescue Exception
      %({"accepted":false})
    end
  end
end

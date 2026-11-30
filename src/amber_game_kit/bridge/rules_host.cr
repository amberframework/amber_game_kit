module AmberGameKit::Bridge
  # Everything the shared exports do, as plain methods: the live world and its
  # save history, the input buffer, the answer holder and the step result.
  # `export_rules` makes one per game and emits thin `fun`s over it, so specs
  # exercise the same code the page calls.
  #
  # *W* includes `AmberGameKit::Rules::World`, *A* is the action JSON type,
  # and *P* answers `P.place(index : Int32) : AmberGameKit::Movement::TileGrid`.
  class RulesHost(W, A, P)
    getter game_identifier : String
    getter input_buffer : InputBuffer
    getter answer_holder : AnswerHolder = AnswerHolder.new
    getter step_result : StepResult = StepResult.new
    getter world : W
    getter history : Saves::WorldHistory

    def initialize(@game_identifier : String, input_capacity : Int32 = InputBuffer::DEFAULT_CAPACITY)
      @input_buffer = InputBuffer.new(input_capacity)
      @world = W.new
      @history = Saves::WorldHistory.begin_new_world
    end

    def answer(text : String) : UInt8*
      answer_holder.answer(text)
    end

    def world_json : String
      world.to_json
    end

    # Replaces the world from plain world JSON (a snapshot); the history stays.
    def load_world(length : Int32) : Int32
      @world = W.from_json(input_buffer.text(length))
      1
    rescue JSON::ParseException | JSON::SerializableError
      0
    end

    def new_world : Int32
      @world = W.new
      @history = Saves::WorldHistory.begin_new_world
      1
    end

    def advance(elapsed_ms : Float64) : Int32
      world.advance(elapsed_ms)
      1
    end

    def apply(length : Int32) : String
      action = A.from_json(input_buffer.text(length))
      result = world.apply(action)
      @history = history.after_one_change if result.accepted?
      result.to_json
    rescue JSON::ParseException | JSON::SerializableError
      world.refusal_for_an_unreadable_action.to_json
    end

    # The world in a `SaveEnvelope`; the input buffer holds the room code.
    def save_json(length : Int32) : String
      Saves::SaveEnvelope.new(game_identifier, W.save_format_migration.current_version, input_buffer.text(length),
        history.world_identifier, history.change_count, history.list_of_hosting_stints, Time.utc.to_unix_ms, world.to_json).to_json
    end

    # Loads a save from the input buffer, running format migrations; this
    # phone becomes the host, so a new hosting stint begins.
    def load_save(length : Int32) : Saves::LoadOutcome
      result = Saves::LoadSave.new(input_buffer.text(length), game_identifier, W.save_format_migration).perform
      envelope = result.envelope
      return result.outcome unless envelope

      @world = W.from_json(envelope.world_json)
      @history = Saves::WorldHistory.continue_from(envelope)
      Saves::LoadOutcome::Loaded
    rescue JSON::ParseException | JSON::SerializableError
      Saves::LoadOutcome::Refused
    end

    def step(place_index : Int32, feet_x : Float64, feet_y : Float64, delta_x : Float64, delta_y : Float64) : StepResult
      grid = P.place(place_index)
      feet = Movement::SlideAlongWalls.new(grid, feet_x, feet_y, delta_x, delta_y).perform
      column = grid.column_at(feet.x)
      row = grid.row_at(feet.y)
      step_result.record(feet, column, row, grid.doorway_at(column, row))
    end

    def route(place_index : Int32, feet_x : Float64, feet_y : Float64, goal_column : Int32, goal_row : Int32) : String
      Movement::FindRouteToTile.new(P.place(place_index), feet_x, feet_y, goal_column, goal_row).perform.to_json
    end

    def action_manifest : String
      W.action_set.manifest.to_json
    end

    def compare_copies(length : Int32) : String
      pair = CopyPair.from_json(input_buffer.text(length))
      CopyComparison.new(true, Saves::CompareCopies.new(pair.first_envelope, pair.second_envelope).perform).to_json
    rescue JSON::ParseException | JSON::SerializableError
      CopyComparison.new(false, Saves::CopyRelation::DifferentWorld).to_json
    end
  end
end

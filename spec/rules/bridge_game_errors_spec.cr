require "../spec_helper"

# A game whose own code raises the errors a real game can: an index past a
# list, an overflow from a non-finite number, an argument its migration
# refuses. Every RulesHost method must answer a refusal instead, since an
# exception escaping a wasm `fun` traps the instance and ends play.
module FragileGame
  struct ActionResult
    include JSON::Serializable
    include AmberGameKit::Rules::ActionResult

    getter? accepted : Bool

    def initialize(@accepted : Bool)
    end
  end

  struct PlayerAction
    include JSON::Serializable

    getter slot : Int32
  end

  class World
    include JSON::Serializable
    include AmberGameKit::Rules::World(PlayerAction)

    getter list_of_slots : Array(Int32) = [0, 0]
    getter list_of_elapsed_ms : Array(Float64) = [] of Float64

    def initialize
    end

    def advance(elapsed_ms : Float64) : Nil
      @list_of_elapsed_ms << elapsed_ms
      raise OverflowError.new if elapsed_ms == 0.25
    end

    def apply(action : PlayerAction) : ActionResult
      list_of_slots[action.slot] += 1
      ActionResult.new(true)
    end

    def refusal_for_an_unreadable_action : ActionResult
      ActionResult.new(false)
    end

    def self.save_format_migration : AmberGameKit::Saves::SaveFormatMigration
      AmberGameKit::Saves::SaveFormatMigration.new(2, [
        AmberGameKit::Saves::MigrationStep.new(1, ->(world_json : String) { raise ArgumentError.new("version 1 saves cannot be read") }),
      ])
    end

    def self.action_set : AmberGameKit::Input::ActionSet
      AmberGameKit::Input::ActionSet.new.button(:use)
    end
  end

  module Atlas
    LIST_OF_PLACES = [AmberGameKit::SpecSupport::TextGrid.new(AmberGameKit::SpecSupport::ROOM_WITH_A_WALL)]

    def self.place(place_index : Int32) : AmberGameKit::Movement::TileGrid
      LIST_OF_PLACES[place_index]
    end
  end
end

private def fragile_host : AmberGameKit::Bridge::RulesHost(FragileGame::World, FragileGame::PlayerAction, FragileGame::Atlas)
  AmberGameKit::Bridge::RulesHost(FragileGame::World, FragileGame::PlayerAction, FragileGame::Atlas).new("fragile", 4_096)
end

private def write_text(host, text : String) : Int32
  host.input_buffer.write(text)
end

describe AmberGameKit::Bridge::RulesHost do
  it "answers the game's refusal when apply raises inside the game's rules" do
    host = fragile_host
    host.apply(write_text(host, %({"slot":7}))).should eq(%({"accepted":false}))
    host.apply(write_text(host, %({"slot":1}))).should eq(%({"accepted":true}))
  end

  it "answers 0 when advance raises, and clamps a non-finite, negative or huge elapsed time" do
    host = fragile_host
    host.advance(0.25).should eq(0)
    host.advance(Float64::INFINITY).should eq(1)
    host.advance(Float64::NAN).should eq(1)
    host.advance(-5.0).should eq(1)
    host.advance(90_000.0).should eq(1)
    host.world.list_of_elapsed_ms.should eq([0.25, 0.0, 0.0, 0.0, AmberGameKit::Bridge::RulesHost::MAX_ELAPSED_MS])
  end

  it "keeps the feet where they were when the place lookup raises" do
    host = fragile_host
    slots = host.step(9, 40.0, 42.0, 3.0, 0.0).slots
    slots[0].should eq(40.0)
    slots[1].should eq(42.0)
    slots[2].should eq(-1.0)
    slots[4].should eq(0.0)
  end

  it "answers an empty route when the place lookup raises" do
    host = fragile_host
    host.route(9, 40.0, 42.0, 1, 1).should eq("[]")
  end

  it "refuses a save whose migration raises" do
    host = fragile_host
    envelope = AmberGameKit::Saves::SaveEnvelope.new("fragile", 1, "BCDF", "world-1", 3_i64,
      [] of AmberGameKit::Saves::HostingStint, 0_i64, %({"list_of_slots":[0,0],"list_of_elapsed_ms":[]}))
    host.load_save(write_text(host, envelope.to_json)).should eq(AmberGameKit::Saves::LoadOutcome::Refused)
  end

  it "answers 0 for a snapshot that is not the world" do
    host = fragile_host
    host.load_world(write_text(host, %({"list_of_slots":"many"}))).should eq(0)
  end

  describe "#last_game_error" do
    it "is nil, and answers null as JSON, until a call is refused" do
      host = fragile_host
      host.apply(write_text(host, %({"slot":1})))
      host.last_game_error.should be_nil
      host.last_error_json.should eq("null")
    end

    it "names the export, the error class and its message for each refusal" do
      host = fragile_host
      host.apply(write_text(host, %({"slot":7})))
      apply_error = host.last_game_error.should_not be_nil
      apply_error.export_name.should eq("apply")
      apply_error.error_class.should eq("IndexError")
      apply_error.message.should eq("Index out of bounds")

      host.advance(0.25)
      advance_error = host.last_game_error.should_not be_nil
      advance_error.export_name.should eq("advance")
      advance_error.error_class.should eq("OverflowError")

      envelope = AmberGameKit::Saves::SaveEnvelope.new("fragile", 1, "BCDF", "world-1", 3_i64,
        [] of AmberGameKit::Saves::HostingStint, 0_i64, %({"list_of_slots":[0,0],"list_of_elapsed_ms":[]}))
      host.load_save(write_text(host, envelope.to_json))
      load_error = host.last_game_error.should_not be_nil
      load_error.export_name.should eq("load_save")
      load_error.error_class.should eq("ArgumentError")
      load_error.message.should eq("version 1 saves cannot be read")

      host.step(9, 40.0, 42.0, 3.0, 0.0)
      host.last_game_error.should_not be_nil
      host.last_error_json.should eq(%({"export_name":"step","error_class":"IndexError","message":"Index out of bounds"}))
    end
  end
end

describe AmberGameKit::Bridge::GameError do
  it "cuts a long message to 200 bytes on a character boundary" do
    long = "é" * 150 # 300 bytes
    error = AmberGameKit::Bridge::GameError.from_exception("apply", ArgumentError.new(long))
    error.message.bytesize.should eq(200)
    error.message.should eq("é" * 100)
    error.message.valid_encoding?.should be_true
    AmberGameKit::Bridge::GameError.message_within_limit("a" + "é" * 100).should eq("a" + "é" * 99)
  end

  it "keeps a short message and an empty one as they are" do
    AmberGameKit::Bridge::GameError.from_exception("route", KeyError.new("no place 9")).message.should eq("no place 9")
    AmberGameKit::Bridge::GameError.from_exception("route", Exception.new).message.should eq("")
  end
end

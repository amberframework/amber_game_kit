require "../spec_helper"

module BridgeSpecGame
  struct ActionResult
    include JSON::Serializable
    include AmberGameKit::Rules::ActionResult

    getter? accepted : Bool
    getter text : String

    def initialize(@accepted : Bool, @text : String = "")
    end
  end

  struct PlayerAction
    include JSON::Serializable

    getter points : Int32
  end

  class World
    include JSON::Serializable
    include AmberGameKit::Rules::World(PlayerAction)

    getter score : Int32 = 0
    getter elapsed_ms : Float64 = 0.0

    def initialize
    end

    def advance(elapsed_ms : Float64) : Nil
      @elapsed_ms += elapsed_ms
    end

    def apply(action : PlayerAction) : ActionResult
      return ActionResult.new(false, "Points cannot go down") if action.points < 0
      @score += action.points
      ActionResult.new(true)
    end

    def refusal_for_an_unreadable_action : ActionResult
      ActionResult.new(false, "That didn't quite work. Try again!")
    end

    # Version 1 called the score "points".
    def self.save_format_migration : AmberGameKit::Saves::SaveFormatMigration
      AmberGameKit::Saves::SaveFormatMigration.new(2, [
        AmberGameKit::Saves::MigrationStep.new(1, ->(world_json : String) { world_json.sub(%("points"), %("score")) }),
      ])
    end

    def self.action_set : AmberGameKit::Input::ActionSet
      AmberGameKit::Input::ActionSet.new.axis2(:move).button(:use)
    end
  end

  module Atlas
    LIST_OF_PLACES = [
      AmberGameKit::SpecSupport::TextGrid.new(AmberGameKit::SpecSupport::ROOM_WITH_A_WALL),
      AmberGameKit::SpecSupport::TextGrid.new(["####", "#.D#", "####"]),
    ]

    def self.place(place_index : Int32) : AmberGameKit::Movement::TileGrid
      LIST_OF_PLACES[place_index]? || LIST_OF_PLACES.first
    end
  end
end

AmberGameKit::Bridge.export_rules(prefix: "bridgespec", world: BridgeSpecGame::World, action: BridgeSpecGame::PlayerAction,
  place_lookup: BridgeSpecGame::Atlas, input_capacity: 4_096)

AmberGameKit::Bridge.export_json("bridgespec", "score_with_bonus", bonus : Int32) do |rules|
  (rules.world.score + bonus).to_s
end

private def host
  AmberGameKit::Bridge::BRIDGESPEC_RULES_HOST
end

private def write_input(text : String) : Int32
  host.input_buffer.write(text)
end

private def answer_text(pointer : UInt8*) : String
  String.new(pointer, bridgespec_output_size)
end

describe AmberGameKit::Bridge do
  before_each { bridgespec_new_world }

  describe "LIST_OF_EXPORT_NAMES" do
    it "lists every shared export and the game's own, prefixed" do
      expected = %w(input_buffer output_size world_json load_world new_world advance apply save_json load_save
        step route action_manifest compare_copies adopt_room_world last_error score_with_bonus).map { |suffix| "bridgespec_#{suffix}" }
      AmberGameKit::Bridge::LIST_OF_EXPORT_NAMES.select(&.starts_with?("bridgespec_")).should eq(expected)
      AmberGameKit::Bridge.list_of_export_names.should eq(AmberGameKit::Bridge::LIST_OF_EXPORT_NAMES)
    end
  end

  describe "the world exports" do
    it "applies actions, counts accepted changes and refuses unreadable JSON" do
      answer_text(bridgespec_apply(write_input(%({"points":3})))).should eq(%({"accepted":true,"text":""}))
      answer_text(bridgespec_apply(write_input(%({"points":-1})))).should contain(%("accepted":false))
      answer_text(bridgespec_apply(write_input("garbage"))).should contain("Try again")
      host.history.change_count.should eq(1)
      answer_text(bridgespec_world_json).should eq(%({"score":3,"elapsed_ms":0.0}))
    end

    it "advances the world and round-trips world JSON" do
      bridgespec_advance(16.5).should eq(1)
      bridgespec_load_world(write_input(%({"score":9,"elapsed_ms":1.0}))).should eq(1)
      host.world.score.should eq(9)
      bridgespec_load_world(write_input("{")).should eq(0)
    end

    it "answers why the latest call was refused through _last_error" do
      bridgespec_load_world(write_input("{")).should eq(0)
      refusal = AmberGameKit::Bridge::GameError.from_json(answer_text(bridgespec_last_error))
      refusal.export_name.should eq("load_world")
      refusal.error_class.should eq("JSON::ParseException")
      refusal.message.should_not be_empty
    end

    it "answers a game-specific export through the same holder" do
      bridgespec_apply(write_input(%({"points":4})))
      answer_text(bridgespec_score_with_bonus(10)).should eq("14")
    end
  end

  describe "the save exports" do
    it "saves an envelope and loads it on another phone as a new hosting stint" do
      bridgespec_apply(write_input(%({"points":5})))
      save_json = answer_text(bridgespec_save_json(write_input("QRST")))
      envelope = AmberGameKit::Saves::SaveEnvelope.from_json(save_json)
      envelope.game_identifier.should eq("bridgespec")
      envelope.game_format_version.should eq(2)
      envelope.room_code.should eq("QRST")
      envelope.change_count.should eq(1)
      envelope.world_matches_its_digest?.should be_true

      bridgespec_new_world
      bridgespec_load_save(write_input(save_json)).should eq(1)
      host.world.score.should eq(5)
      host.history.world_identifier.should eq(envelope.world_identifier)
      host.history.list_of_hosting_stints.size.should eq(2)
    end

    it "migrates an old save, refuses a newer one and refuses a damaged one" do
      old_save = AmberGameKit::SpecSupport.envelope(game_identifier: "bridgespec", game_format_version: 1,
        world_json: %({"points":7,"elapsed_ms":0.0}))
      bridgespec_load_save(write_input(old_save.to_json)).should eq(1)
      host.world.score.should eq(7)

      newer_save = AmberGameKit::SpecSupport.envelope(game_identifier: "bridgespec", game_format_version: 3)
      bridgespec_load_save(write_input(newer_save.to_json)).should eq(-1)
      bridgespec_load_save(write_input("nonsense")).should eq(0)
    end

    it "compares two copies from the input buffer" do
      first = AmberGameKit::SpecSupport.envelope(change_count: 2_i64)
      second = AmberGameKit::SpecSupport.envelope(change_count: 6_i64)
      pair_json = %({"first_envelope":#{first.to_json},"second_envelope":#{second.to_json}})
      answer_text(bridgespec_compare_copies(write_input(pair_json))).should eq(%({"readable":true,"copy_relation":"ancestor"}))
      answer_text(bridgespec_compare_copies(write_input("{}"))).should eq(%({"readable":false,"copy_relation":"different_world"}))
    end
  end

  describe "the movement exports" do
    it "fills the eight step slots in the design's order" do
      slots = Slice.new(bridgespec_step(1, 30.0, 26.0, 12.0, 0.0), 8)
      slots.to_a.should eq([42.0, 26.0, 2.0, 1.0, 1.0, 2.0, 40.0, 50.0])
      slots = Slice.new(bridgespec_step(0, 24.0, 26.0, 4.0, 0.0), 8)
      slots.to_a.should eq([28.0, 26.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0])
    end

    it "answers a route as points" do
      answer_text(bridgespec_route(0, 24.0, 26.0, 2, 1)).should eq(%([{"x":40.0,"y":26.0}]))
    end

    it "answers the action manifest" do
      answer_text(bridgespec_action_manifest).should contain(%("action_identifier":"move","action_kind":"axis2"))
    end
  end
end

describe AmberGameKit::Bridge::InputBuffer do
  describe "#text" do
    it "clamps a length outside the buffer" do
      buffer = AmberGameKit::Bridge::InputBuffer.new(4)
      buffer.write("abcdef").should eq(4)
      buffer.text(99).should eq("abcd")
      buffer.text(-3).should eq("")
    end
  end
end

describe AmberGameKit::Bridge::AnswerHolder do
  describe "#answer" do
    it "keeps the last answer until the next one" do
      holder = AmberGameKit::Bridge::AnswerHolder.new
      pointer = holder.answer("first")
      String.new(pointer, holder.output_size).should eq("first")
      holder.answer("second answer")
      holder.last_output.should eq("second answer")
      holder.output_size.should eq(13)
    end
  end
end

describe AmberGameKit::Bridge::RulesHost do
  describe "#adopt_room_world" do
    before_each { host.new_world }

    it "takes the room's world id and history from a party copy of the same world, with a new stint" do
      host.apply(write_input(%({"points":5})))
      party_copy = AmberGameKit::Saves::SaveEnvelope.from_json(host.save_json(write_input("BCDF")))
      host.new_world
      adoption = {world_identifier: party_copy.world_identifier, world_json: %({"score":9,"elapsed_ms":0.0}), party_copy: party_copy}.to_json
      host.adopt_room_world(write_input(adoption)).should eq(AmberGameKit::Bridge::AdoptionOutcome::FromPartyCopy)
      host.world.score.should eq(9)
      host.history.world_identifier.should eq(party_copy.world_identifier)
      host.history.change_count.should eq(party_copy.change_count)
      host.history.list_of_hosting_stints.size.should eq(party_copy.list_of_hosting_stints.size + 1)
      AmberGameKit::Saves::SaveEnvelope.from_json(host.save_json(write_input("BCDF"))).world_identifier.should eq(party_copy.world_identifier)
    end

    it "takes only the room's world id when it has no party copy of that world" do
      party_copy = AmberGameKit::Saves::SaveEnvelope.from_json(host.save_json(write_input("BCDF")))
      host.new_world
      adoption = {world_identifier: "room-world", world_json: %({"score":2,"elapsed_ms":0.0}), party_copy: party_copy}.to_json
      host.adopt_room_world(write_input(adoption)).should eq(AmberGameKit::Bridge::AdoptionOutcome::FromRoomWorldOnly)
      host.history.world_identifier.should eq("room-world")
      host.history.change_count.should eq(0)
      host.history.list_of_hosting_stints.size.should eq(1)
    end

    it "refuses an unreadable world or world id and keeps the world it had" do
      host.apply(write_input(%({"points":4})))
      world_identifier = host.history.world_identifier
      host.adopt_room_world(write_input({world_identifier: "bad id!", world_json: "{}"}.to_json)).should eq(AmberGameKit::Bridge::AdoptionOutcome::Refused)
      host.adopt_room_world(write_input({world_identifier: "room-world", world_json: "[]"}.to_json)).should eq(AmberGameKit::Bridge::AdoptionOutcome::Refused)
      host.world.score.should eq(4)
      host.history.world_identifier.should eq(world_identifier)
    end
  end
end

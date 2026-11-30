require "../spec_helper"

private def migration_to_version_3 : AmberGameKit::Saves::SaveFormatMigration
  AmberGameKit::Saves::SaveFormatMigration.new(3, [
    AmberGameKit::Saves::MigrationStep.new(1, ->(world_json : String) { world_json.sub("score", "points") }),
    AmberGameKit::Saves::MigrationStep.new(2, ->(world_json : String) { world_json.sub("}", %(,"level":1})) }),
  ])
end

describe AmberGameKit::Saves::LoadSave do
  describe "#perform" do
    it "loads a save at the current version unchanged" do
      envelope = AmberGameKit::SpecSupport.envelope(game_format_version: 3)
      result = AmberGameKit::Saves::LoadSave.new(envelope.to_json, "probe", migration_to_version_3).perform
      result.outcome.should eq(AmberGameKit::Saves::LoadOutcome::Loaded)
      result.envelope.try(&.world_json).should eq(%({"score":1}))
    end

    it "runs the whole migration chain on an old save" do
      envelope = AmberGameKit::SpecSupport.envelope(game_format_version: 1)
      result = AmberGameKit::Saves::LoadSave.new(envelope.to_json, "probe", migration_to_version_3).perform
      result.loaded?.should be_true
      upgraded = result.envelope
      upgraded.should_not be_nil
      if upgraded
        upgraded.world_json.should eq(%({"points":1,"level":1}))
        upgraded.game_format_version.should eq(3)
        upgraded.world_matches_its_digest?.should be_true
      end
    end

    it "refuses a save from a newer game version with the page's message" do
      envelope = AmberGameKit::SpecSupport.envelope(game_format_version: 4)
      result = AmberGameKit::Saves::LoadSave.new(envelope.to_json, "probe", migration_to_version_3).perform
      result.outcome.should eq(AmberGameKit::Saves::LoadOutcome::Newer)
      result.message.should eq("This save is from a newer version; refresh to update")
    end

    it "answers Newer for a newer kit format" do
      save_json = AmberGameKit::SpecSupport.envelope.to_json.sub(%("kit_format_version":1), %("kit_format_version":2))
      AmberGameKit::Saves::LoadSave.new(save_json, "probe", migration_to_version_3).perform.outcome.should eq(AmberGameKit::Saves::LoadOutcome::Newer)
    end

    it "refuses a gap in the migration chain" do
      migration = AmberGameKit::Saves::SaveFormatMigration.new(3, [
        AmberGameKit::Saves::MigrationStep.new(2, ->(world_json : String) { world_json }),
      ])
      envelope = AmberGameKit::SpecSupport.envelope(game_format_version: 1)
      AmberGameKit::Saves::LoadSave.new(envelope.to_json, "probe", migration).perform.outcome.should eq(AmberGameKit::Saves::LoadOutcome::Refused)
    end

    it "refuses another game's save, a damaged save and unreadable text" do
      migration = AmberGameKit::Saves::SaveFormatMigration.new
      other_game = AmberGameKit::SpecSupport.envelope(game_identifier: "saga").to_json
      damaged = AmberGameKit::SpecSupport.envelope.to_json.sub(%(score\\":1), %(score\\":2))
      [other_game, damaged, "not json"].each do |save_json|
        AmberGameKit::Saves::LoadSave.new(save_json, "probe", migration).perform.outcome.should eq(AmberGameKit::Saves::LoadOutcome::Refused)
      end
    end
  end
end

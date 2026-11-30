require "../spec_helper"

describe AmberGameKit::Saves::SaveEnvelope do
  it "writes every field of the design's format" do
    envelope = AmberGameKit::SpecSupport.envelope
    save_json = envelope.to_json
    %w(kit_format_version game_identifier game_format_version room_code world_identifier change_count
      list_of_hosting_stints written_at_unix_ms world_sha256 world_json).each do |field_name|
      save_json.should contain(%("#{field_name}":))
    end
    save_json.should start_with(%({"kit_format_version":1,))
  end

  it "round-trips through JSON" do
    envelope = AmberGameKit::SpecSupport.envelope(change_count: 7_i64)
    AmberGameKit::Saves::SaveEnvelope.from_json(envelope.to_json).should eq(envelope)
  end

  describe "#world_matches_its_digest?" do
    it "is true for an envelope it made" do
      AmberGameKit::SpecSupport.envelope.world_matches_its_digest?.should be_true
    end

    it "is false when the world JSON was changed" do
      tampered = AmberGameKit::SpecSupport.envelope.to_json.sub(%(score\\":1), %(score\\":9))
      AmberGameKit::Saves::SaveEnvelope.from_json(tampered).world_matches_its_digest?.should be_false
    end
  end
end

describe AmberGameKit::Saves::WorldHistory do
  it "begins a new world with a 128-bit identifier and one stint at change 0" do
    history = AmberGameKit::Saves::WorldHistory.begin_new_world
    history.world_identifier.size.should eq(32)
    history.change_count.should eq(0)
    history.list_of_hosting_stints.size.should eq(1)
    history.list_of_hosting_stints.first.stint_identifier.size.should eq(16)
  end

  it "starts a new stint when a phone continues a save" do
    envelope = AmberGameKit::SpecSupport.envelope(change_count: 5_i64)
    history = AmberGameKit::Saves::WorldHistory.continue_from(envelope)
    history.list_of_hosting_stints.size.should eq(2)
    history.list_of_hosting_stints.last.first_change_count.should eq(5)
    history.after_one_change.change_count.should eq(6)
  end
end

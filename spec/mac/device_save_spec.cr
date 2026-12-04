require "./spec_helper"
require "file_utils"

private def drive(world : PocketRally::World, history : AmberGameKit::Saves::WorldHistory, player : String) : AmberGameKit::Saves::WorldHistory
  result = world.apply(PocketRally::PlayerAction.new(player, "drive", 0.5, 1.0))
  result.accepted? ? history.after_one_change : history
end

describe "the Mac's device save" do
  it "writes the kit's SaveEnvelope that a phone's RulesHost loads, and the phone's later save descends from it" do
    folder = File.join(Dir.tempdir, "gk8-device-save-#{Random::Secure.hex(6)}")
    path = AmberGameKit::Mac::DeviceSavePath.new("spec.pocket-rally", folder)
    world = PocketRally::World.new
    history = AmberGameKit::Saves::WorldHistory.begin_new_world
    history = drive(world, history, "mac-keyboard")
    AmberGameKit::Mac::WriteDeviceSave.new(path, "pocket_rally", 1, history, world.to_json).perform
    File.info(path.file).permissions.value.should eq 0o600
    mac_copy = AmberGameKit::Saves::SaveEnvelope.from_json(File.read(path.file))

    host = AmberGameKit::Bridge::RulesHost(PocketRally::World, PocketRally::PlayerAction, PocketRally::Atlas).new("pocket_rally")
    length = host.input_buffer.write(File.read(path.file))
    host.load_save(length).should eq AmberGameKit::Saves::LoadOutcome::Loaded
    2.times do |index|
      length = host.input_buffer.write(PocketRally::PlayerAction.new("phone-#{index}", "drive", 0.0, 1.0).to_json)
      host.apply(length)
    end
    length = host.input_buffer.write("")
    phone_copy = AmberGameKit::Saves::SaveEnvelope.from_json(host.save_json(length))

    AmberGameKit::Saves::CompareCopies.new(mac_copy, phone_copy).perform.should eq AmberGameKit::Saves::CopyRelation::Ancestor
    AmberGameKit::Saves::CompareCopies.new(phone_copy, mac_copy).perform.should eq AmberGameKit::Saves::CopyRelation::Descendant
  ensure
    FileUtils.rm_rf(folder) if folder
  end

  it "reads its own save back and refuses another game's" do
    folder = File.join(Dir.tempdir, "gk8-device-save-#{Random::Secure.hex(6)}")
    path = AmberGameKit::Mac::DeviceSavePath.new("spec.pocket-rally", folder)
    migration = PocketRally::World.save_format_migration
    AmberGameKit::Mac::ReadDeviceSave.new(path, "pocket_rally", migration).perform.envelope.should be_nil
    world = PocketRally::World.new
    AmberGameKit::Mac::WriteDeviceSave.new(path, "pocket_rally", 1, AmberGameKit::Saves::WorldHistory.begin_new_world, world.to_json).perform
    AmberGameKit::Mac::ReadDeviceSave.new(path, "pocket_rally", migration).perform.envelope.should_not be_nil
    refused = AmberGameKit::Mac::ReadDeviceSave.new(path, "another_game", migration).perform
    refused.envelope.should be_nil
    refused.message.should eq AmberGameKit::Saves::LoadSave::OTHER_GAME_MESSAGE
  ensure
    FileUtils.rm_rf(folder) if folder
  end
end

require "./spec_helper"
require "../../src/amber_game_kit/mac/relay/party_copy_pacer"

describe "AmberGameKit::Mac::PartyCopyPacer's allowance" do
  it "matches the relay's per-room party_copy allowance" do
    party_copy = AmberGameKit::Relay::MessageKindSet.new(61_440)["party_copy"]
    party_copy.allowance_scope.per_room?.should be_true
    party_copy.burst.should eq AmberGameKit::Mac::PartyCopyPacer::BURST
    (1000.0 / party_copy.messages_per_second).should be_close(AmberGameKit::Mac::PartyCopyPacer::EVERY_MS, 0.001)
  end
end

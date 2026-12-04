require "./spec_helper"
require "../../src/amber_game_kit/mac/relay/seat_moved_close_code"

describe "AmberGameKit::Mac::SEAT_MOVED_CLOSE_CODE" do
  it "equals the code the relay's registry closes a moved seat's socket with" do
    AmberGameKit::Mac::SEAT_MOVED_CLOSE_CODE.should eq AmberGameKit::Relay::Registry::SEAT_MOVED_CLOSE_CODE
  end
end

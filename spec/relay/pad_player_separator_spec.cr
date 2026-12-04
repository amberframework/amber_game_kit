require "./spec_helper"
require "../../src/amber_game_kit/mac/device_seat"

describe "AmberGameKit::Mac::DeviceSeat::PAD_PLAYER_SEPARATOR" do
  it "makes pad players a relay screen identifier can never spell, so no phone takes a Mac's pad" do
    keyboard_player = "m-0123456789abcdef0123"
    keyboard_player.matches?(AmberGameKit::Relay::Registry::SCREEN_ID_PATTERN).should be_true
    pad_player = AmberGameKit::Mac::DeviceSeat.controller_player(0, keyboard_player)
    pad_player.should eq "m-0123456789abcdef0123.p1"
    pad_player.matches?(AmberGameKit::Relay::Registry::SCREEN_ID_PATTERN).should be_false
  end
end

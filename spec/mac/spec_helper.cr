require "spec"
require "../../src/amber_game_kit/mac"

# A key table with the given macOS key codes held.
def keyboard_holding(*list_of_codes : UInt16) : LibGameShell::Keyboard
  keyboard = LibGameShell::Keyboard.new
  list_of_codes.each { |code| keyboard.held[code] = 1_u8 }
  keyboard
end

# A racing game's actions (Pocket Rally's): two axes and one button.
def rally_actions : AmberGameKit::Input::ActionSet
  AmberGameKit::Input::ActionSet.new.axis1(:steer).axis1(:throttle).button(:honk)
end

require "./relay/support/*"

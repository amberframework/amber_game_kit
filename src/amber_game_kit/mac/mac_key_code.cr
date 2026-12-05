module AmberGameKit::Mac
  # macOS virtual key codes (Carbon's kVK_ values), and the page's
  # KeyboardEvent.code names for them, so bindings use the same names on
  # both builds (mac-design.md section 7, config/bindings.json).
  module MacKeyCode
    A           =   0_u16
    S           =   1_u16
    D           =   2_u16
    W           =  13_u16
    RETURN      =  36_u16
    SPACE       =  49_u16
    ESCAPE      =  53_u16
    LEFT_ARROW  = 123_u16
    RIGHT_ARROW = 124_u16
    DOWN_ARROW  = 125_u16
    UP_ARROW    = 126_u16

    # Number literals, so the key_code_for macro can read the table at compile time.
    KEY_CODE_BY_CODE_NAME = {
      "KeyA" => 0_u16, "KeyS" => 1_u16, "KeyD" => 2_u16, "KeyF" => 3_u16, "KeyH" => 4_u16, "KeyG" => 5_u16,
      "KeyZ" => 6_u16, "KeyX" => 7_u16, "KeyC" => 8_u16, "KeyV" => 9_u16, "KeyB" => 11_u16, "KeyQ" => 12_u16,
      "KeyW" => 13_u16, "KeyE" => 14_u16, "KeyR" => 15_u16, "KeyY" => 16_u16, "KeyT" => 17_u16, "KeyO" => 31_u16,
      "KeyU" => 32_u16, "KeyI" => 34_u16, "KeyP" => 35_u16, "KeyL" => 37_u16, "KeyJ" => 38_u16, "KeyK" => 40_u16,
      "KeyN" => 45_u16, "KeyM" => 46_u16,
      "Digit1" => 18_u16, "Digit2" => 19_u16, "Digit3" => 20_u16, "Digit4" => 21_u16, "Digit6" => 22_u16,
      "Digit5" => 23_u16, "Digit9" => 25_u16, "Digit7" => 26_u16, "Digit8" => 28_u16, "Digit0" => 29_u16,
      "Enter" => 36_u16, "Tab" => 48_u16, "Space" => 49_u16, "Backspace" => 51_u16, "Escape" => 53_u16,
      "ArrowLeft" => 123_u16, "ArrowRight" => 124_u16, "ArrowDown" => 125_u16, "ArrowUp" => 126_u16,
    }

    # The macOS key code for a KeyboardEvent.code name, or nil for a name the table does not hold.
    def self.from_code_name(code_name : String) : UInt16?
      KEY_CODE_BY_CODE_NAME[code_name]?
    end

    # The key code for a name, looked up while compiling: a name the table
    # does not hold stops the build and the message names it. The settings
    # file build_mac_app.rb writes from config/bindings.json uses this.
    macro key_code_for(code_name)
      {% key_code = ::AmberGameKit::Mac::MacKeyCode::KEY_CODE_BY_CODE_NAME[code_name] %}
      {% unless key_code
           raise "config/bindings.json names the key #{code_name}, which AmberGameKit::Mac::MacKeyCode does not know " +
                 "(known: #{::AmberGameKit::Mac::MacKeyCode::KEY_CODE_BY_CODE_NAME.keys.join(", ").id})"
         end %}
      {{ key_code }}
    end
  end
end

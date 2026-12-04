module AmberGameKit::Mac
  # macOS virtual key codes (Carbon's kVK_ values), and the page's
  # KeyboardEvent.code names for them, so bindings use the same names on
  # both builds (mac-design.md section 7).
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

    KEY_CODE_BY_CODE_NAME = {
      "KeyA" => A, "KeyS" => S, "KeyD" => D, "KeyW" => W, "Enter" => RETURN, "Space" => SPACE, "Escape" => ESCAPE,
      "ArrowLeft" => LEFT_ARROW, "ArrowRight" => RIGHT_ARROW, "ArrowDown" => DOWN_ARROW, "ArrowUp" => UP_ARROW,
    }

    # The macOS key code for a KeyboardEvent.code name, or nil for a name the table does not hold.
    def self.from_code_name(code_name : String) : UInt16?
      KEY_CODE_BY_CODE_NAME[code_name]?
    end
  end
end

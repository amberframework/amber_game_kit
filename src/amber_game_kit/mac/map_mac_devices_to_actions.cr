module AmberGameKit::Mac
  # When a frame starts, then the keyboard and every seated controller are
  # read into one PlayerInput per seat. The keyboard follows the game's
  # KeyboardBindings (the kit page layer's defaults unless the game's
  # config/bindings.json replaces an action's keys); controllers use the
  # page's pad defaults (web/kit/input/gamepad.js):
  #   axis1 "throttle": the right trigger; other axis1: the left stick's x
  #   axis2: the left stick (a held d-pad wins)
  #   first non-menu button: button A; "menu": the menu button
  # Sticks use the page's 0.15 dead zone and rescale.
  struct MapMacDevicesToActions
    STICK_DEAD_ZONE = 0.15

    def initialize(action_set : AmberGameKit::Input::ActionSet, @keyboard : LibGameShell::Keyboard,
                   @controller_by_slot : Hash(Int32, LibGameShell::Controller), @list_of_seats : Array(DeviceSeat),
                   @list_of_buttons_held_last_frame : Hash(String, Array(String)),
                   @keyboard_bindings : KeyboardBindings = KeyboardBindings.defaults_for(action_set))
      @action_set = action_set
    end

    def perform : Array(PlayerInput)
      @list_of_seats.map { |seat| input_for(seat) }
    end

    private def input_for(seat : DeviceSeat) : PlayerInput
      axis_value_by_action = {} of String => Float64
      vector_value_by_action = {} of String => {Float64, Float64}
      list_of_held_buttons = [] of String
      controller = seat.keyboard? ? nil : @controller_by_slot[seat.controller_slot]?
      @action_set.list_of_actions.each do |action|
        identifier = action.action_identifier
        case action.action_kind
        when .axis1?
          axis_value_by_action[identifier] = controller ? controller_axis(identifier, controller) : keyboard_axis(identifier)
        when .axis2?
          vector_value_by_action[identifier] = controller ? controller_vector(controller) : keyboard_vector(identifier)
        when .button?
          list_of_held_buttons << identifier if controller ? controller_button?(identifier, controller) : keyboard_button?(identifier)
        end
      end
      held_before = @list_of_buttons_held_last_frame[seat.player_identifier]? || [] of String
      list_of_pressed_buttons = list_of_held_buttons.reject { |button| held_before.includes?(button) }
      PlayerInput.new(seat.player_identifier, axis_value_by_action, vector_value_by_action, list_of_held_buttons, list_of_pressed_buttons)
    end

    private def first_button : String?
      @action_set.list_of_actions.find { |action| action.action_kind.button? && action.action_identifier != "menu" }.try(&.action_identifier)
    end

    private def key_held?(code : UInt16) : Bool
      @keyboard.held[code] != 0
    end

    private def any_key_held?(list_of_codes : Array(UInt16)) : Bool
      list_of_codes.any? { |code| key_held?(code) }
    end

    # Keys for the same direction count once; opposite directions cancel.
    private def keyboard_axis(identifier : String) : Float64
      binding = @keyboard_bindings.key_binding_for(identifier)
      negative = any_key_held?(binding.list_of_negative_keys) ? -1.0 : 0.0
      positive = any_key_held?(binding.list_of_positive_keys) ? 1.0 : 0.0
      (negative + positive).clamp(-1.0, 1.0)
    end

    private def keyboard_vector(identifier : String) : {Float64, Float64}
      binding = @keyboard_bindings.key_binding_for(identifier)
      x = (any_key_held?(binding.list_of_right_keys) ? 1.0 : 0.0) - (any_key_held?(binding.list_of_left_keys) ? 1.0 : 0.0)
      y = (any_key_held?(binding.list_of_down_keys) ? 1.0 : 0.0) - (any_key_held?(binding.list_of_up_keys) ? 1.0 : 0.0)
      length = Math.sqrt(x * x + y * y)
      length > 1.0 ? {x / length, y / length} : {x, y}
    end

    private def keyboard_button?(identifier : String) : Bool
      any_key_held?(@keyboard_bindings.key_binding_for(identifier).list_of_keys)
    end

    private def controller_axis(identifier : String, controller : LibGameShell::Controller) : Float64
      return controller.right_trigger.to_f64.clamp(0.0, 1.0) if identifier == "throttle"
      dead_zoned(controller.left_x.to_f64, 0.0)[0]
    end

    # GameController reports the stick with +y up; actions are in screen terms (+y down).
    private def controller_vector(controller : LibGameShell::Controller) : {Float64, Float64}
      pad_x = (controller.dpad_right != 0 ? 1.0 : 0.0) - (controller.dpad_left != 0 ? 1.0 : 0.0)
      pad_y = (controller.dpad_down != 0 ? 1.0 : 0.0) - (controller.dpad_up != 0 ? 1.0 : 0.0)
      if pad_x != 0.0 || pad_y != 0.0
        length = Math.sqrt(pad_x * pad_x + pad_y * pad_y)
        return {pad_x / length, pad_y / length}
      end
      dead_zoned(controller.left_x.to_f64, -controller.left_y.to_f64)
    end

    private def controller_button?(identifier : String, controller : LibGameShell::Controller) : Bool
      return controller.button_menu != 0 if identifier == "menu"
      return controller.button_a != 0 if identifier == first_button
      false
    end

    # The page's radial dead zone: inside it nothing, outside it rescaled to reach 1 at the edge.
    private def dead_zoned(x : Float64, y : Float64) : {Float64, Float64}
      length = Math.sqrt(x * x + y * y)
      return {0.0, 0.0} if length < STICK_DEAD_ZONE
      scaled = Math.min(1.0, (length - STICK_DEAD_ZONE) / (1.0 - STICK_DEAD_ZONE))
      {x / length * scaled, y / length * scaled}
    end
  end
end

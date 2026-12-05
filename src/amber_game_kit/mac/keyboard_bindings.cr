module AmberGameKit::Mac
  # The keys of one action, by direction (macOS key codes):
  #   axis1: negative (-1) and positive (+1) keys; held keys add, clamped
  #   axis2: left, right, up and down keys, cut to unit length (screen terms, +y down)
  #   button: keys
  # The same shape as an action's entry in a game's config/bindings.json,
  # where keys are named by KeyboardEvent.code (see docs/guide.md).
  struct KeyBinding
    LIST_OF_DIRECTIONS = %w(negative positive left right up down keys)

    getter list_of_negative_keys : Array(UInt16)
    getter list_of_positive_keys : Array(UInt16)
    getter list_of_left_keys : Array(UInt16)
    getter list_of_right_keys : Array(UInt16)
    getter list_of_up_keys : Array(UInt16)
    getter list_of_down_keys : Array(UInt16)
    getter list_of_keys : Array(UInt16)

    def initialize(negative : Array(UInt16) = [] of UInt16, positive : Array(UInt16) = [] of UInt16,
                   left : Array(UInt16) = [] of UInt16, right : Array(UInt16) = [] of UInt16,
                   up : Array(UInt16) = [] of UInt16, down : Array(UInt16) = [] of UInt16,
                   keys : Array(UInt16) = [] of UInt16)
      @list_of_negative_keys = negative
      @list_of_positive_keys = positive
      @list_of_left_keys = left
      @list_of_right_keys = right
      @list_of_up_keys = up
      @list_of_down_keys = down
      @list_of_keys = keys
    end

    # The directions that have keys.
    def list_of_bound_directions : Array(String)
      {"negative" => list_of_negative_keys, "positive" => list_of_positive_keys, "left" => list_of_left_keys,
       "right" => list_of_right_keys, "up" => list_of_up_keys, "down" => list_of_down_keys, "keys" => list_of_keys,
      }.reject { |_, list_of_codes| list_of_codes.empty? }.keys
    end
  end

  # Every action's keys. The defaults are exactly the kit page layer's
  # (web/kit/input/keyboard.js defaultKeyboardBindings); a game's
  # config/bindings.json replaces the keys of each action it names and
  # leaves every other action on its defaults, on both builds.
  struct KeyboardBindings
    getter key_binding_by_action : Hash(String, KeyBinding)

    def initialize(@key_binding_by_action : Hash(String, KeyBinding) = {} of String => KeyBinding)
    end

    # The page layer's defaults for a game's actions:
    #   axis2: arrows and WASD
    #   axis1 "throttle": Up / W positive
    #   other axis1: Left / A negative, Right / D positive
    #   first non-menu button: Space, Enter; "menu": Escape
    def self.defaults_for(action_set : AmberGameKit::Input::ActionSet) : KeyboardBindings
      bindings = {} of String => KeyBinding
      primary_button = action_set.list_of_actions.find { |action| action.action_kind.button? && action.action_identifier != "menu" }
      action_set.list_of_actions.each do |action|
        identifier = action.action_identifier
        case action.action_kind
        when .axis2?
          bindings[identifier] = KeyBinding.new(
            left: [MacKeyCode::LEFT_ARROW, MacKeyCode::A], right: [MacKeyCode::RIGHT_ARROW, MacKeyCode::D],
            up: [MacKeyCode::UP_ARROW, MacKeyCode::W], down: [MacKeyCode::DOWN_ARROW, MacKeyCode::S])
        when .axis1?
          bindings[identifier] = if identifier == "throttle"
                                   KeyBinding.new(positive: [MacKeyCode::UP_ARROW, MacKeyCode::W])
                                 else
                                   KeyBinding.new(negative: [MacKeyCode::LEFT_ARROW, MacKeyCode::A],
                                     positive: [MacKeyCode::RIGHT_ARROW, MacKeyCode::D])
                                 end
        when .button?
          if identifier == "menu"
            bindings[identifier] = KeyBinding.new(keys: [MacKeyCode::ESCAPE])
          elsif primary_button && primary_button.action_identifier == identifier
            bindings[identifier] = KeyBinding.new(keys: [MacKeyCode::SPACE, MacKeyCode::RETURN])
          end
        end
      end
      KeyboardBindings.new(bindings)
    end

    # These bindings with each action *overrides* names given its keys instead.
    def overridden_by(overrides : KeyboardBindings) : KeyboardBindings
      KeyboardBindings.new(key_binding_by_action.merge(overrides.key_binding_by_action))
    end

    def key_binding_for(action_identifier : String) : KeyBinding
      key_binding_by_action[action_identifier]? || KeyBinding.new
    end

    # What is wrong with these bindings for a game's actions: an action the
    # game does not declare (a typo in config/bindings.json), or a direction
    # the action's kind does not have. The page throws on the same mistakes.
    def list_of_problems_for(action_set : AmberGameKit::Input::ActionSet) : Array(String)
      list_of_problems = [] of String
      key_binding_by_action.each do |identifier, binding|
        action = action_set.list_of_actions.find { |candidate| candidate.action_identifier == identifier }
        unless action
          list_of_problems << "bindings name the action #{identifier}, which the game does not declare"
          next
        end
        list_of_allowed = if action.action_kind.axis1?
                            %w(negative positive)
                          elsif action.action_kind.axis2?
                            %w(left right up down)
                          elsif action.action_kind.button?
                            %w(keys)
                          else
                            [] of String
                          end
        binding.list_of_bound_directions.each do |direction|
          list_of_problems << "bindings give #{identifier} (#{action.action_kind.to_s.downcase}) the direction #{direction}" unless list_of_allowed.includes?(direction)
        end
      end
      list_of_problems
    end
  end

  # A game's config/bindings.json does not fit its actions.
  class KeyboardBindingsError < AmberGameKit::Error
  end
end

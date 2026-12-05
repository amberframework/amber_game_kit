module AmberGameKit::Mac
  # One player's controls for one frame, by the game's declared action
  # names: axis1 values, axis2 vectors (screen terms, +y down), the buttons
  # held now and the buttons pressed since the last frame.
  struct PlayerInput
    getter player_identifier : String
    getter axis_value_by_action : Hash(String, Float64)
    getter vector_value_by_action : Hash(String, {Float64, Float64})
    getter list_of_held_buttons : Array(String)
    getter list_of_pressed_buttons : Array(String)

    def initialize(@player_identifier : String, @axis_value_by_action : Hash(String, Float64),
                   @vector_value_by_action : Hash(String, {Float64, Float64}), @list_of_held_buttons : Array(String),
                   @list_of_pressed_buttons : Array(String))
    end

    def axis(action_identifier : String) : Float64
      axis_value_by_action[action_identifier]? || 0.0
    end

    def pressed?(action_identifier : String) : Bool
      list_of_pressed_buttons.includes?(action_identifier)
    end

    def held?(action_identifier : String) : Bool
      list_of_held_buttons.includes?(action_identifier)
    end
  end
end

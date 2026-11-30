require "json"

module AmberGameKit::Input
  # What kind of control an action is; the page binds each kind to default
  # keys, touch and gamepad controls.
  enum ActionKind
    # A vector in screen terms (+x right, +y down).
    Axis2
    # One value, -1..1 or 0..1.
    Axis1
    Button
    # A point on the play field.
    TapTarget

    def to_json(json : JSON::Builder) : Nil
      json.string(to_s.underscore)
    end
  end
end

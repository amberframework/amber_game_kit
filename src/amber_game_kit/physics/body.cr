require "json"

module AmberGameKit::Physics
  # One moving circle: a car, a ball, a crate. Speeds are world pixels per
  # second; `friction_per_second` is the share of speed lost each second.
  # A mass of zero or less makes the body immovable by other bodies.
  struct Body
    include JSON::Serializable

    getter position : Movement::Point
    getter velocity : Movement::Point
    getter heading : Float64
    getter radius : Float64
    getter mass : Float64
    getter friction_per_second : Float64
    getter max_speed : Float64
    getter restitution : Float64

    def initialize(@position : Movement::Point, @velocity : Movement::Point = Movement::Point.new(0.0, 0.0), @heading : Float64 = 0.0,
                   @radius : Float64 = 8.0, @mass : Float64 = 1.0, @friction_per_second : Float64 = 0.0,
                   @max_speed : Float64 = Float64::MAX, @restitution : Float64 = 0.0)
    end

    def moved_to(new_position : Movement::Point) : Body
      copy_with(position: new_position)
    end

    def moving_at(new_velocity : Movement::Point) : Body
      copy_with(velocity: new_velocity)
    end

    def inverse_mass : Float64
      mass > 0.0 ? 1.0 / mass : 0.0
    end

    private def copy_with(position : Movement::Point = @position, velocity : Movement::Point = @velocity) : Body
      Body.new(position, velocity, heading, radius, mass, friction_per_second, max_speed, restitution)
    end
  end
end

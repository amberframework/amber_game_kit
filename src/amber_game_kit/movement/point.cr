require "json"

module AmberGameKit::Movement
  # A position or a vector in world pixels (+x right, +y down).
  record Point, x : Float64, y : Float64 do
    include JSON::Serializable

    def +(other : Point) : Point
      Point.new(x + other.x, y + other.y)
    end

    def -(other : Point) : Point
      Point.new(x - other.x, y - other.y)
    end

    def *(factor : Float64) : Point
      Point.new(x * factor, y * factor)
    end

    def dot(other : Point) : Float64
      x * other.x + y * other.y
    end

    def length : Float64
      Math.sqrt(dot(self))
    end
  end
end

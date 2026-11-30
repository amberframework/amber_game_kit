module AmberGameKit::Movement
  # The top-left corner of the view over a map, in world pixels. A map smaller
  # than the view sits in its middle; a bigger map scrolls, clamped to its
  # edges. `Fixed` never scrolls: it is the following camera with a dead zone
  # covering the whole map, so it always aims at the map's center.
  struct Camera
    enum Mode
      Fixed
      FollowPlayer
    end

    getter mode : Mode
    getter view_width : Float64
    getter view_height : Float64
    getter map_width : Float64
    getter map_height : Float64

    def initialize(@mode : Mode, @view_width : Float64, @view_height : Float64, @map_width : Float64, @map_height : Float64)
    end

    def top_left_for(focus : Point) : Point
      aim = mode.fixed? ? Point.new(map_width / 2.0, map_height / 2.0) : focus
      Point.new(along(aim.x, view_width, map_width), along(aim.y, view_height, map_height))
    end

    private def along(center : Float64, view_size : Float64, map_size : Float64) : Float64
      return (map_size - view_size) / 2.0 if map_size <= view_size
      (center - view_size / 2.0).clamp(0.0, map_size - view_size)
    end
  end
end

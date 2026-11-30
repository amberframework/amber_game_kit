module AmberGameKit::Movement
  # When a walker moves by (delta_x, delta_y), then its feet move in small
  # steps, one axis at a time, so it slides along a wall instead of stopping.
  struct SlideAlongWalls
    STEP_LENGTH = 4.0
    MOST_STEPS  =  16

    def initialize(@grid : TileGrid, @feet_x : Float64, @feet_y : Float64, @delta_x : Float64, @delta_y : Float64, @feet_box : FeetBox = FeetBox.new)
    end

    def perform : Point
      step_count = ((@delta_x.abs + @delta_y.abs) / STEP_LENGTH).ceil.to_i.clamp(1, MOST_STEPS)
      step_x = @delta_x / step_count
      step_y = @delta_y / step_count
      x = @feet_x
      y = @feet_y
      step_count.times do
        x += step_x if feet_fit?(x + step_x, y)
        y += step_y if feet_fit?(x, y + step_y)
      end
      Point.new(x, y)
    end

    # True when the feet box centered at (x, y) overlaps no blocked tile.
    private def feet_fit?(x : Float64, y : Float64) : Bool
      left_column = @grid.column_at(x - @feet_box.half_width)
      right_column = @grid.column_at(x + @feet_box.half_width - 0.01)
      top_row = @grid.row_at(y - @feet_box.top)
      bottom_row = @grid.row_at(y + @feet_box.bottom - 0.01)
      (top_row..bottom_row).all? do |row|
        (left_column..right_column).all? { |column| @grid.open?(column, row) }
      end
    end
  end
end

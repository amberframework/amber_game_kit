module AmberGameKit::Movement
  # A tile map the kit can walk, route and collide against. A game's compiled
  # place enum and a data-loaded chapter map both implement it.
  module TileGrid
    alias Tile = {Int32, Int32}

    NEIGHBOR_STEPS = [{1, 0}, {-1, 0}, {0, 1}, {0, -1}]

    abstract def tile_size : Int32
    abstract def columns : Int32
    abstract def rows : Int32

    # True for walls, furniture and every tile outside the map.
    abstract def blocked?(column : Int32, row : Int32) : Bool

    abstract def doorway_at(column : Int32, row : Int32) : Doorway?

    def open?(column : Int32, row : Int32) : Bool
      !blocked?(column, row)
    end

    def column_at(x : Float64) : Int32
      (x / tile_size).floor.to_i
    end

    def row_at(y : Float64) : Int32
      (y / tile_size).floor.to_i
    end

    def width : Float64
      columns.to_f * tile_size
    end

    def height : Float64
      rows.to_f * tile_size
    end

    # Where a walker stands on a tile: the center, a little toward the bottom
    # so the feet sit on the tile (8, 10 on a 16 px tile).
    def standing_point_on(column : Int32, row : Int32) : Point
      Point.new(column.to_f * tile_size + tile_size / 2.0, row.to_f * tile_size + tile_size * 5.0 / 8.0)
    end

    # The tiles a route to a tapped tile may end on: the tile itself when it
    # is open, otherwise its open neighbors. A game overrides this to aim at
    # the open tiles that face an object covering the tapped tile.
    def list_of_goal_tiles_for(goal_column : Int32, goal_row : Int32) : Array(Tile)
      return [{goal_column, goal_row}] if open?(goal_column, goal_row)
      list_of_tiles = [] of Tile
      NEIGHBOR_STEPS.each do |(step_column, step_row)|
        column = goal_column + step_column
        row = goal_row + step_row
        list_of_tiles << {column, row} if open?(column, row)
      end
      list_of_tiles
    end
  end
end

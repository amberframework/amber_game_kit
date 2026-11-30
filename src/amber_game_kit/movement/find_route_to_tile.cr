module AmberGameKit::Movement
  # When a player taps a tile, then a breadth-first search over open tiles
  # finds the standing points to walk through to reach it (empty when no
  # route exists).
  struct FindRouteToTile
    def initialize(@grid : TileGrid, @feet_x : Float64, @feet_y : Float64, @goal_column : Int32, @goal_row : Int32)
    end

    def perform : Array(Point)
      list_of_goal_tiles = @grid.list_of_goal_tiles_for(@goal_column, @goal_row)
      return [] of Point if list_of_goal_tiles.empty?

      start = {@grid.column_at(@feet_x), @grid.row_at(@feet_y)}
      came_from = {start => start}
      frontier = Deque(TileGrid::Tile).new
      frontier.push(start)
      reached_goal = nil
      while tile = frontier.shift?
        if list_of_goal_tiles.includes?(tile)
          reached_goal = tile
          break
        end
        TileGrid::NEIGHBOR_STEPS.each do |(step_column, step_row)|
          neighbor = {tile[0] + step_column, tile[1] + step_row}
          next if came_from.has_key?(neighbor)
          next if @grid.blocked?(neighbor[0], neighbor[1])
          came_from[neighbor] = tile
          frontier.push(neighbor)
        end
      end
      return [] of Point unless reached_goal

      list_of_points_back_to_start(came_from, start, reached_goal)
    end

    private def list_of_points_back_to_start(came_from : Hash(TileGrid::Tile, TileGrid::Tile), start : TileGrid::Tile, reached_goal : TileGrid::Tile) : Array(Point)
      list_of_tiles = [] of TileGrid::Tile
      cursor = reached_goal
      while cursor != start
        list_of_tiles.unshift(cursor)
        cursor = came_from[cursor]
      end
      list_of_tiles.map { |(column, row)| @grid.standing_point_on(column, row) }
    end
  end
end

module AmberGameKit::Physics
  # When a body overlaps blocked tiles, then it is pushed out of each one and
  # the part of its velocity going into the wall is removed (restitution 0,
  # sliding along the wall) or reflected and scaled by its restitution.
  struct ResolveBodyAgainstTiles
    def initialize(@body : Body, @grid : Movement::TileGrid)
    end

    def perform : Body
      body = @body
      list_of_blocked_tiles_near(body).each do |(column, row)|
        body = pushed_out_of_tile(body, column, row)
      end
      body
    end

    private def list_of_blocked_tiles_near(body : Body) : Array(Movement::TileGrid::Tile)
      center = body.position
      list_of_tiles = [] of Movement::TileGrid::Tile
      (@grid.row_at(center.y - body.radius)..@grid.row_at(center.y + body.radius)).each do |row|
        (@grid.column_at(center.x - body.radius)..@grid.column_at(center.x + body.radius)).each do |column|
          list_of_tiles << {column, row} if @grid.blocked?(column, row)
        end
      end
      list_of_tiles
    end

    private def pushed_out_of_tile(body : Body, column : Int32, row : Int32) : Body
      size = @grid.tile_size.to_f
      left = column * size
      top = row * size
      center = body.position
      nearest = Movement::Point.new(center.x.clamp(left, left + size), center.y.clamp(top, top + size))
      offset = center - nearest
      distance = offset.length
      return body if distance >= body.radius

      normal, depth = if distance > 0.0
                        {offset * (1.0 / distance), body.radius - distance}
                      else
                        normal_out_of_tile(center, left, top, size, body.radius)
                      end
      moved = body.moved_to(center + normal * depth)
      speed_into_wall = moved.velocity.dot(normal)
      return moved if speed_into_wall >= 0.0
      moved.moving_at(moved.velocity - normal * (speed_into_wall * (1.0 + body.restitution)))
    end

    # The center sits inside the tile: leave through the nearest edge.
    private def normal_out_of_tile(center : Movement::Point, left : Float64, top : Float64, size : Float64, radius : Float64) : {Movement::Point, Float64}
      list_of_exits = [
        {Movement::Point.new(-1.0, 0.0), center.x - left},
        {Movement::Point.new(1.0, 0.0), left + size - center.x},
        {Movement::Point.new(0.0, -1.0), center.y - top},
        {Movement::Point.new(0.0, 1.0), top + size - center.y},
      ]
      normal, gap = list_of_exits.min_by { |(_, edge_gap)| edge_gap }
      {normal, gap + radius}
    end
  end
end

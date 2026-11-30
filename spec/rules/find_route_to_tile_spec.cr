require "../spec_helper"

private def grid
  AmberGameKit::SpecSupport::TextGrid.new(AmberGameKit::SpecSupport::ROOM_WITH_A_WALL)
end

private def tile_of(point : AmberGameKit::Movement::Point) : {Int32, Int32}
  {(point.x / 16).floor.to_i, (point.y / 16).floor.to_i}
end

describe AmberGameKit::Movement::FindRouteToTile do
  describe "#perform" do
    it "walks around the wall to the tapped tile" do
      # From (1, 3) the wall at (3, 3) forces the walk down and around: five tiles.
      list_of_points = AmberGameKit::Movement::FindRouteToTile.new(grid, 24.0, 58.0, 4, 3).perform
      list_of_tiles = list_of_points.map { |point| tile_of(point) }
      list_of_tiles.last.should eq({4, 3})
      list_of_tiles.none? { |(column, row)| grid.blocked?(column, row) }.should be_true
      list_of_tiles.size.should eq(5)
    end

    it "steps between neighboring tiles only" do
      list_of_points = AmberGameKit::Movement::FindRouteToTile.new(grid, 24.0, 58.0, 4, 3).perform
      list_of_tiles = [{1, 3}] + list_of_points.map { |point| tile_of(point) }
      list_of_tiles.each_cons_pair do |from, to|
        ((from[0] - to[0]).abs + (from[1] - to[1]).abs).should eq(1)
      end
    end

    it "answers standing points at the tile center, a little low" do
      list_of_points = AmberGameKit::Movement::FindRouteToTile.new(grid, 24.0, 26.0, 2, 1).perform
      list_of_points.should eq([AmberGameKit::Movement::Point.new(40.0, 26.0)])
    end

    it "ends beside a tapped wall tile" do
      list_of_points = AmberGameKit::Movement::FindRouteToTile.new(grid, 24.0, 26.0, 2, 2).perform
      goal = tile_of(list_of_points.last)
      [{1, 2}, {2, 1}, {2, 3}].should contain(goal)
    end

    it "answers no points when no open tile is near the goal" do
      AmberGameKit::Movement::FindRouteToTile.new(grid, 24.0, 26.0, 20, 20).perform.should be_empty
    end
  end
end

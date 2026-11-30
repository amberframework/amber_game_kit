require "../spec_helper"

private def grid
  AmberGameKit::SpecSupport::TextGrid.new(AmberGameKit::SpecSupport::OPEN_FIELD)
end

describe AmberGameKit::Movement::SlideAlongWalls do
  describe "#perform" do
    it "moves freely across open floor" do
      feet = AmberGameKit::Movement::SlideAlongWalls.new(grid, 60.0, 60.0, 10.0, -6.0).perform
      feet.should eq(AmberGameKit::Movement::Point.new(70.0, 54.0))
    end

    it "slides along a wall when moving diagonally into it" do
      # Feet top is 4 px above the point; the wall row ends at y = 16.
      feet = AmberGameKit::Movement::SlideAlongWalls.new(grid, 60.0, 22.0, 12.0, -12.0).perform
      feet.x.should eq(72.0)
      feet.y.should be >= 20.0
      feet.y.should be < 22.0
    end

    it "stops at a wall when moving straight into it" do
      feet = AmberGameKit::Movement::SlideAlongWalls.new(grid, 30.0, 60.0, -20.0, 0.0).perform
      feet.y.should eq(60.0)
      feet.x.should be >= 21.0
    end

    it "never moves the feet box into a blocked tile however long the move" do
      feet = AmberGameKit::Movement::SlideAlongWalls.new(grid, 60.0, 60.0, 500.0, 500.0).perform
      feet.x.should be <= 16.0 * 9 - 5.0
      feet.y.should be <= 16.0 * 7 - 3.0
    end
  end
end

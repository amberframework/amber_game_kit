require "../spec_helper"

private def follow_camera
  AmberGameKit::Movement::Camera.new(AmberGameKit::Movement::Camera::Mode::FollowPlayer, 192.0, 256.0, 640.0, 480.0)
end

describe AmberGameKit::Movement::Camera do
  describe "#top_left_for" do
    it "centers the view on the player in the middle of a big map" do
      follow_camera.top_left_for(AmberGameKit::Movement::Point.new(320.0, 240.0)).should eq(AmberGameKit::Movement::Point.new(224.0, 112.0))
    end

    it "clamps to the top-left edge" do
      follow_camera.top_left_for(AmberGameKit::Movement::Point.new(10.0, 10.0)).should eq(AmberGameKit::Movement::Point.new(0.0, 0.0))
    end

    it "clamps to the bottom-right edge" do
      follow_camera.top_left_for(AmberGameKit::Movement::Point.new(630.0, 470.0)).should eq(AmberGameKit::Movement::Point.new(448.0, 224.0))
    end

    it "keeps a map smaller than the view in its middle" do
      camera = AmberGameKit::Movement::Camera.new(AmberGameKit::Movement::Camera::Mode::FollowPlayer, 400.0, 300.0, 192.0, 256.0)
      camera.top_left_for(AmberGameKit::Movement::Point.new(5.0, 250.0)).should eq(AmberGameKit::Movement::Point.new(-104.0, -22.0))
    end

    it "never scrolls in Fixed mode" do
      camera = AmberGameKit::Movement::Camera.new(AmberGameKit::Movement::Camera::Mode::Fixed, 192.0, 256.0, 640.0, 480.0)
      list_of_corners = [{0.0, 0.0}, {640.0, 480.0}, {320.0, 10.0}].map do |(x, y)|
        camera.top_left_for(AmberGameKit::Movement::Point.new(x, y))
      end
      list_of_corners.uniq.should eq([AmberGameKit::Movement::Point.new(224.0, 112.0)])
    end
  end
end

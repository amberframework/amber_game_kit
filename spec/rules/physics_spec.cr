require "../spec_helper"

private def point(x : Float64, y : Float64) : AmberGameKit::Movement::Point
  AmberGameKit::Movement::Point.new(x, y)
end

private def field
  AmberGameKit::SpecSupport::TextGrid.new(AmberGameKit::SpecSupport::OPEN_FIELD)
end

private def list_of_moving_bodies : Array(AmberGameKit::Physics::Body)
  [
    AmberGameKit::Physics::Body.new(point(40.0, 40.0), point(300.0, 120.0), radius: 6.0, friction_per_second: 0.5, restitution: 0.6),
    AmberGameKit::Physics::Body.new(point(110.0, 70.0), point(-250.0, -40.0), radius: 7.0, mass: 2.0, restitution: 0.3),
    AmberGameKit::Physics::Body.new(point(80.0, 90.0), point(10.0, -400.0), radius: 5.0, max_speed: 200.0),
  ]
end

private def run_frames(list_of_frame_ms : Array(Float64)) : AmberGameKit::Physics::PhysicsStep
  list_of_bodies = list_of_moving_bodies
  clock = AmberGameKit::Physics::PhysicsClock.new
  step = AmberGameKit::Physics::PhysicsStep.new(list_of_bodies, clock, 0)
  list_of_frame_ms.each do |elapsed_ms|
    step = AmberGameKit::Physics::AdvanceBodies.new(step.list_of_bodies, step.clock, elapsed_ms, field).perform
  end
  step
end

describe AmberGameKit::Physics::AdvanceBodies do
  describe "#perform" do
    it "gives exactly the same bodies however the frames split the time" do
      one_frame = run_frames([120.0])
      twelve_frames = run_frames([10.0] * 12)
      uneven_frames = run_frames([7.5] * 16)
      jittery_frames = run_frames([3.0, 40.0, 16.0, 17.0, 20.5, 23.5])
      twelve_frames.list_of_bodies.should eq(one_frame.list_of_bodies)
      uneven_frames.list_of_bodies.should eq(one_frame.list_of_bodies)
      jittery_frames.list_of_bodies.should eq(one_frame.list_of_bodies)
      one_frame.clock.should eq(twelve_frames.clock)
    end

    it "runs fixed 1/60 s steps and keeps the leftover time" do
      step = AmberGameKit::Physics::AdvanceBodies.new(list_of_moving_bodies, AmberGameKit::Physics::PhysicsClock.new, 40.0, field).perform
      step.step_count.should eq(2)
      step.clock.accumulated_ticks.should eq(400)
    end

    it "runs at most eight steps a frame and counts the dropped ones" do
      step = AmberGameKit::Physics::AdvanceBodies.new(list_of_moving_bodies, AmberGameKit::Physics::PhysicsClock.new, 200.0, field).perform
      step.step_count.should eq(8)
      step.clock.dropped_step_count.should eq(4)
      step.clock.accumulated_ticks.should eq(0)
    end

    it "leaves the caller's array as it was" do
      list_of_bodies = list_of_moving_bodies
      before = list_of_bodies.dup
      AmberGameKit::Physics::AdvanceBodies.new(list_of_bodies, AmberGameKit::Physics::PhysicsClock.new, 100.0, field).perform
      list_of_bodies.should eq(before)
    end

    it "applies friction and caps speed" do
      list_of_bodies = [
        AmberGameKit::Physics::Body.new(point(80.0, 60.0), point(60.0, 0.0), friction_per_second: 6.0),
        AmberGameKit::Physics::Body.new(point(80.0, 30.0), point(600.0, 0.0), radius: 2.0, max_speed: 30.0),
      ]
      step = AmberGameKit::Physics::AdvanceBodies.new(list_of_bodies, AmberGameKit::Physics::PhysicsClock.new, 1000.0 / 60.0, field).perform
      step.list_of_bodies[0].velocity.x.should be_close(54.0, 1e-9)
      step.list_of_bodies[1].velocity.x.should eq(30.0)
      step.list_of_bodies[1].position.x.should be_close(80.5, 1e-9)
    end
  end
end

describe AmberGameKit::Physics::ResolveBodyAgainstTiles do
  describe "#perform" do
    it "leaves a body clear of walls alone" do
      body = AmberGameKit::Physics::Body.new(point(60.0, 60.0), point(5.0, 5.0))
      AmberGameKit::Physics::ResolveBodyAgainstTiles.new(body, field).perform.should eq(body)
    end

    it "pushes a body out of a wall and slides it along with restitution 0" do
      body = AmberGameKit::Physics::Body.new(point(60.0, 20.0), point(30.0, -40.0), radius: 8.0)
      resolved = AmberGameKit::Physics::ResolveBodyAgainstTiles.new(body, field).perform
      resolved.position.y.should be_close(24.0, 1e-9)
      resolved.velocity.should eq(point(30.0, 0.0))
    end

    it "bounces a body off a wall by its restitution" do
      body = AmberGameKit::Physics::Body.new(point(60.0, 20.0), point(30.0, -40.0), radius: 8.0, restitution: 0.5)
      resolved = AmberGameKit::Physics::ResolveBodyAgainstTiles.new(body, field).perform
      resolved.velocity.should eq(point(30.0, 20.0))
    end

    it "pushes a body whose center is inside a wall out through the nearest edge" do
      body = AmberGameKit::Physics::Body.new(point(60.0, 14.0), point(0.0, -10.0), radius: 4.0)
      resolved = AmberGameKit::Physics::ResolveBodyAgainstTiles.new(body, field).perform
      resolved.position.y.should be_close(20.0, 1e-9)
      resolved.velocity.y.should eq(0.0)
    end
  end
end

describe AmberGameKit::Physics::ResolveBodyAgainstBody do
  describe "#perform" do
    it "leaves bodies that do not touch alone" do
      first = AmberGameKit::Physics::Body.new(point(0.0, 0.0), radius: 4.0)
      second = AmberGameKit::Physics::Body.new(point(10.0, 0.0), radius: 4.0)
      AmberGameKit::Physics::ResolveBodyAgainstBody.new(first, second).perform.should eq({first, second})
    end

    it "separates overlapping bodies by inverse mass" do
      first = AmberGameKit::Physics::Body.new(point(0.0, 0.0), radius: 5.0, mass: 1.0)
      second = AmberGameKit::Physics::Body.new(point(7.0, 0.0), radius: 5.0, mass: 2.0)
      moved_first, moved_second = AmberGameKit::Physics::ResolveBodyAgainstBody.new(first, second).perform
      moved_first.position.x.should be_close(-2.0, 1e-9)
      moved_second.position.x.should be_close(8.0, 1e-9)
    end

    it "swaps velocities in a head-on elastic hit between equal masses" do
      first = AmberGameKit::Physics::Body.new(point(0.0, 0.0), point(10.0, 0.0), radius: 5.0, restitution: 1.0)
      second = AmberGameKit::Physics::Body.new(point(9.0, 0.0), point(-4.0, 0.0), radius: 5.0, restitution: 1.0)
      moved_first, moved_second = AmberGameKit::Physics::ResolveBodyAgainstBody.new(first, second).perform
      moved_first.velocity.x.should be_close(-4.0, 1e-9)
      moved_second.velocity.x.should be_close(10.0, 1e-9)
    end

    it "never moves an immovable body" do
      wall_post = AmberGameKit::Physics::Body.new(point(0.0, 0.0), radius: 5.0, mass: 0.0, restitution: 1.0)
      ball = AmberGameKit::Physics::Body.new(point(6.0, 0.0), point(-10.0, 0.0), radius: 5.0, restitution: 1.0)
      moved_post, moved_ball = AmberGameKit::Physics::ResolveBodyAgainstBody.new(wall_post, ball).perform
      moved_post.should eq(wall_post)
      moved_ball.position.x.should be_close(10.0, 1e-9)
      moved_ball.velocity.x.should be_close(10.0, 1e-9)
    end
  end
end

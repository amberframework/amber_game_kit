module AmberGameKit::Physics
  # When a frame's time has passed, then the bodies move in fixed 1/60 s
  # steps from the clock's accumulator: each step applies friction, caps
  # speed, moves every body, and resolves tile and body collisions. A frame
  # runs at most eight steps; the rest are dropped and counted on the clock.
  # The caller's array is never changed.
  struct AdvanceBodies
    def initialize(@list_of_bodies : Array(Body), @clock : PhysicsClock, @elapsed_ms : Float64, @grid : Movement::TileGrid)
    end

    def perform : PhysicsStep
      ticks = @clock.accumulated_ticks + PhysicsClock.ticks_for(@elapsed_ms)
      due_step_count = ticks // PhysicsClock::TICKS_PER_STEP
      leftover_ticks = ticks % PhysicsClock::TICKS_PER_STEP
      step_count = Math.min(due_step_count, PhysicsClock::MOST_STEPS_PER_FRAME.to_i64).to_i
      dropped_step_count = due_step_count - step_count

      list_of_bodies = @list_of_bodies.dup
      step_count.times { list_of_bodies = bodies_after_one_step(list_of_bodies) }
      clock = PhysicsClock.new(leftover_ticks, @clock.dropped_step_count + dropped_step_count)
      PhysicsStep.new(list_of_bodies, clock, step_count)
    end

    private def bodies_after_one_step(list_of_bodies : Array(Body)) : Array(Body)
      list_of_moved = list_of_bodies.map { |body| ResolveBodyAgainstTiles.new(moved_one_step(body), @grid).perform }
      list_of_moved.each_index do |first_index|
        (first_index + 1...list_of_moved.size).each do |second_index|
          first, second = ResolveBodyAgainstBody.new(list_of_moved[first_index], list_of_moved[second_index]).perform
          list_of_moved[first_index] = first
          list_of_moved[second_index] = second
        end
      end
      list_of_moved
    end

    private def moved_one_step(body : Body) : Body
      step_seconds = PhysicsClock::STEP_SECONDS
      velocity = body.velocity * (1.0 - body.friction_per_second * step_seconds).clamp(0.0, 1.0)
      speed = velocity.length
      velocity = velocity * (body.max_speed / speed) if speed > body.max_speed
      body.moving_at(velocity).moved_to(body.position + velocity * step_seconds)
    end
  end
end

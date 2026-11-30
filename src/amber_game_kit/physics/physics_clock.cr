require "json"

module AmberGameKit::Physics
  # The fixed-step accumulator a world keeps between frames. Time is counted
  # in whole ticks of 1/60,000 s so a step is exactly 1,000 ticks and the same
  # elapsed time gives the same steps however the frames split it.
  struct PhysicsClock
    include JSON::Serializable

    TICKS_PER_MILLISECOND =        60
    TICKS_PER_STEP        = 1_000_i64
    STEP_SECONDS          = 1.0 / 60.0
    MOST_STEPS_PER_FRAME  = 8

    getter accumulated_ticks : Int64
    getter dropped_step_count : Int64

    def initialize(@accumulated_ticks : Int64 = 0_i64, @dropped_step_count : Int64 = 0_i64)
    end

    def self.ticks_for(elapsed_ms : Float64) : Int64
      (elapsed_ms * TICKS_PER_MILLISECOND).round.to_i64
    end
  end
end

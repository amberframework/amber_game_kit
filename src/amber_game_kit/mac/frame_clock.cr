module AmberGameKit::Mac
  # The frame's elapsed time, clamped like the page's frame loop (at most
  # 100 ms, never negative). The shell itself keeps every per-frame
  # measurement in fixed C buffers (the interval between frames, the frame
  # work time from the frame callback's start to the command buffer's
  # commit, the GPU time and the playtest's response times), so measuring a
  # run never grows the game's heap; the class methods copy them out.
  struct FrameClock
    MAX_ELAPSED_MS  = 100.0
    SAMPLE_CAPACITY = 1 << 16

    def elapsed_ms_from(shell_elapsed_ms : Float64) : Float64
      return 0.0 unless shell_elapsed_ms.finite?
      shell_elapsed_ms.clamp(0.0, MAX_ELAPSED_MS)
    end

    # The interval between frame starts so far, in ms.
    def self.list_of_interval_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_frame_interval_samples(buffer, capacity) }
    end

    # The shell's frame work times so far, in ms (frame callback start to command-buffer commit).
    def self.list_of_frame_work_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_frame_work_samples(buffer, capacity) }
    end

    # The GPU time of each frame so far, in ms.
    def self.list_of_gpu_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_gpu_time_samples(buffer, capacity) }
    end

    # Wall-clock ms from each answered timed key post to the end of the GPU
    # work of the first frame that showed it.
    def self.list_of_response_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_response_samples(buffer, capacity) }
    end

    private def self.read_samples(& : Float64*, Int32 -> Int32) : Array(Float64)
      buffer = Slice(Float64).new(SAMPLE_CAPACITY)
      count = yield buffer.to_unsafe, SAMPLE_CAPACITY
      buffer[0, count].to_a
    end

    # The nearest-rank percentile (0.0 for no values).
    def self.percentile(list_of_values : Array(Float64), share : Float64) : Float64
      return 0.0 if list_of_values.empty?
      sorted = list_of_values.sort
      sorted[((sorted.size - 1) * share).round.to_i]
    end
  end
end

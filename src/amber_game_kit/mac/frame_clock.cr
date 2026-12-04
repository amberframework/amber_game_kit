module AmberGameKit::Mac
  # The frame's elapsed time, clamped like the page's frame loop (at most
  # 100 ms, never negative), and the intervals between frames for the
  # playtest report. Frame work time is measured by the shell itself, from
  # the frame callback's start to the command buffer's commit.
  class FrameClock
    MAX_ELAPSED_MS = 100.0

    getter list_of_interval_ms : Array(Float64) = [] of Float64

    def elapsed_ms_from(shell_elapsed_ms : Float64) : Float64
      return 0.0 unless shell_elapsed_ms.finite?
      list_of_interval_ms << shell_elapsed_ms if shell_elapsed_ms > 0.0
      shell_elapsed_ms.clamp(0.0, MAX_ELAPSED_MS)
    end

    SAMPLE_CAPACITY = 1 << 16

    # The shell's frame work times so far, in ms (frame callback start to command-buffer commit).
    def self.list_of_frame_work_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_frame_work_samples(buffer, capacity) }
    end

    # The GPU time of each frame so far, in ms.
    def self.list_of_gpu_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_gpu_time_samples(buffer, capacity) }
    end

    # Wall-clock ms from each answered playtest key post to the end of the GPU
    # work of the first frame that showed it.
    def self.list_of_response_ms : Array(Float64)
      read_samples { |buffer, capacity| LibGameShell.game_shell_response_samples(buffer, capacity) }
    end

    private def self.read_samples(& : Float64*, Int32 -> Int32) : Array(Float64)
      buffer = Slice(Float64).new(SAMPLE_CAPACITY)
      count = yield buffer.to_unsafe, SAMPLE_CAPACITY
      buffer[0, count].to_a
    end

    def self.percentile(list_of_values : Array(Float64), share : Float64) : Float64
      return 0.0 if list_of_values.empty?
      sorted = list_of_values.sort
      sorted[((sorted.size - 1) * share).round.to_i]
    end
  end
end

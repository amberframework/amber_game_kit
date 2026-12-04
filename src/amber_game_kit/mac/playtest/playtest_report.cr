module AmberGameKit::Mac::Playtest
  # p50, p95 and max of one per-frame measure, and how many samples it has.
  struct Distribution
    include JSON::Serializable

    getter p50 : Float64
    getter p95 : Float64
    getter max : Float64
    getter count : Int32

    def initialize(@p50 : Float64, @p95 : Float64, @max : Float64, @count : Int32)
    end

    def self.of(list_of_values : Array(Float64)) : Distribution
      Distribution.new(FrameClock.percentile(list_of_values, 0.5), FrameClock.percentile(list_of_values, 0.95),
        list_of_values.max? || 0.0, list_of_values.size)
    end
  end

  struct FrameCounts
    include JSON::Serializable

    getter rendered : Int64
    getter recorded : Int64
    getter dropped_by_recorder : Int64
    getter drawables_presented : Int64
    getter stills_written : Int64

    def initialize(@rendered : Int64, @recorded : Int64, @dropped_by_recorder : Int64, @drawables_presented : Int64, @stills_written : Int64)
    end
  end

  struct FrameIntervals
    include JSON::Serializable

    getter p50 : Float64
    getter p95 : Float64
    getter max : Float64
    getter count : Int32
    getter hitches_over_25_ms : Int32
    getter note : String

    def initialize(@p50 : Float64, @p95 : Float64, @max : Float64, @count : Int32, @hitches_over_25_ms : Int32, @note : String)
    end
  end

  struct InputToRendered
    include JSON::Serializable

    getter p50 : Float64
    getter p95 : Float64
    getter max : Float64
    getter count : Int32
    getter note : String

    def initialize(@p50 : Float64, @p95 : Float64, @max : Float64, @count : Int32, @note : String)
    end
  end

  # Which of the shell's input and output routes the run exercised.
  struct RoutesProven
    include JSON::Serializable

    getter? keys_through_application : Bool
    getter? keys_through_window : Bool
    getter? window_presented : Bool
    getter controller : String

    def initialize(@keys_through_application : Bool, @keys_through_window : Bool, @window_presented : Bool, @controller : String)
    end
  end

  struct KeysPosted
    include JSON::Serializable

    getter through_application : Int64
    getter through_window : Int64

    def initialize(@through_application : Int64, @through_window : Int64)
    end
  end

  struct SessionLocked
    include JSON::Serializable

    getter? at_start : Bool
    getter? at_end : Bool

    def initialize(@at_start : Bool, @at_end : Bool)
    end
  end

  # The report a --playtest run writes (tooling/mac_playtest.rb judges the
  # stages and the save, tooling/budget_check.rb the budgets).
  class PlaytestReport
    include JSON::Serializable

    REPORT_FORMAT = "amber_game_kit.mac_playtest/1"

    getter report_format : String = REPORT_FORMAT
    getter game : String
    getter list_of_stage_results : Array(StageResult)
    getter expected_stage_count : Int32
    getter? all_stages_passed : Bool
    getter frames : FrameCounts
    getter frame_work_ms : Distribution
    getter frame_interval_ms : FrameIntervals
    getter gpu_ms : Distribution
    getter input_to_rendered_ms : InputToRendered
    getter routes_proven : RoutesProven
    getter keys_posted : KeysPosted
    getter dropped_physics_steps : Int64
    # What the game says identifies the saved world (run 2, --check-save, must load the same).
    getter save_fingerprint : String
    getter save_file : String
    getter save_writes : Int32
    getter list_of_memory_samples : Array(MemorySample)
    getter memory_note : String
    getter elapsed_ms : Float64
    getter wall_clock_seconds : Float64
    getter session_locked : SessionLocked
    # The game's own facts (laps, distances), shown, not judged by the kit.
    getter game_facts : Hash(String, String)

    def initialize(@game : String, @list_of_stage_results : Array(StageResult), @expected_stage_count : Int32,
                   @frames : FrameCounts, @frame_work_ms : Distribution, @frame_interval_ms : FrameIntervals,
                   @gpu_ms : Distribution, @input_to_rendered_ms : InputToRendered, @routes_proven : RoutesProven,
                   @keys_posted : KeysPosted, @dropped_physics_steps : Int64, @save_fingerprint : String,
                   @save_file : String, @save_writes : Int32, @list_of_memory_samples : Array(MemorySample),
                   @memory_note : String, @elapsed_ms : Float64, @wall_clock_seconds : Float64,
                   @session_locked : SessionLocked, @game_facts : Hash(String, String))
      @all_stages_passed = list_of_stage_results.size == expected_stage_count && list_of_stage_results.all?(&.passed?)
    end
  end

  # The report a --check-save run writes: what the relaunched app loaded.
  struct SaveCheckReport
    include JSON::Serializable

    getter loaded_save_fingerprint : String
    getter save_message : String
    getter save_file : String

    def initialize(@loaded_save_fingerprint : String, @save_message : String, @save_file : String)
    end
  end

  # When a playtest run ends, then the game's stage results and memory
  # samples are put together with everything the shell measured into one
  # PlaytestReport.
  struct BuildPlaytestReport
    HITCH_INTERVAL_MS = 25.0
    RESPONSE_NOTE     = "wall clock from a timed key post (only the post the script tracks to a visible change; " \
                        "held to the next frame, as a key pressed between frames) to the end of the GPU work of the " \
                        "first frame showing it; display presentation adds at most one refresh when the window is on screen"
    CONTROLLER_ROUTE = "simulated GCController placed in a slot directly; connect/disconnect notifications not exercised"

    def initialize(@game : String, @list_of_stage_results : Array(StageResult), @expected_stage_count : Int32,
                   @memory_sampler : MemorySampler, @dropped_physics_steps : Int64, @save_fingerprint : String,
                   @save_path : DeviceSavePath, @save_writes : Int32, @elapsed_ms : Float64,
                   @wall_clock_seconds : Float64, @session_locked_at_start : Bool, @game_facts : Hash(String, String))
    end

    def perform : PlaytestReport
      counters = LibGameShell::Counters.new
      LibGameShell.game_shell_counters(pointerof(counters))
      intervals = FrameClock.list_of_interval_ms
      response = Distribution.of(FrameClock.list_of_response_ms)
      sampling_note = "#{@memory_sampler.sampling_frame_count} frames ran a full GC.collect for a memory sample; " \
                      "their work times and the intervals after them are included"
      PlaytestReport.new(
        game: @game, list_of_stage_results: @list_of_stage_results, expected_stage_count: @expected_stage_count,
        frames: FrameCounts.new(counters.frames_rendered, counters.frames_recorded, counters.frames_dropped_by_recorder,
          counters.drawables_presented, counters.stills_written),
        frame_work_ms: Distribution.of(FrameClock.list_of_frame_work_ms),
        frame_interval_ms: FrameIntervals.new(FrameClock.percentile(intervals, 0.5), FrameClock.percentile(intervals, 0.95),
          intervals.max? || 0.0, intervals.size, intervals.count { |interval| interval > HITCH_INTERVAL_MS }, sampling_note),
        gpu_ms: Distribution.of(FrameClock.list_of_gpu_ms),
        input_to_rendered_ms: InputToRendered.new(response.p50, response.p95, response.max, response.count, RESPONSE_NOTE),
        routes_proven: RoutesProven.new(counters.keys_routed_through_application > 0, counters.keys_routed_through_window > 0,
          counters.drawables_presented > 0, CONTROLLER_ROUTE),
        keys_posted: KeysPosted.new(counters.keys_routed_through_application, counters.keys_routed_through_window),
        dropped_physics_steps: @dropped_physics_steps, save_fingerprint: @save_fingerprint,
        save_file: @save_path.file.to_s, save_writes: @save_writes,
        list_of_memory_samples: @memory_sampler.list_of_memory_samples,
        memory_note: "every #{(MemorySampler::EVERY_MS / 1000).to_i} s: a full collection, then the live heap, the heap size and the resident footprint",
        elapsed_ms: @elapsed_ms, wall_clock_seconds: @wall_clock_seconds,
        session_locked: SessionLocked.new(@session_locked_at_start, LibGameShell.game_shell_session_locked == 1),
        game_facts: @game_facts)
    end
  end
end

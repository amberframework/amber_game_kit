module AmberGameKit::Mac::Playtest
  # Memory at one moment of the run: bytes the collector holds live after a
  # full collection, its heap size, and the process's resident footprint
  # (which also shows native memory the collector never sees).
  struct MemorySample
    include JSON::Serializable

    getter at_ms : Float64
    getter live_heap_bytes : UInt64
    getter heap_size_bytes : UInt64
    getter resident_kib : Int64

    def initialize(@at_ms : Float64, @live_heap_bytes : UInt64, @heap_size_bytes : UInt64, @resident_kib : Int64)
    end
  end

  # When the run reaches the next sampling moment (every EVERY_MS), then a
  # full collection runs and one MemorySample is kept. The list is allocated
  # once for the longest run, so sampling never grows the heap it measures.
  # The collection runs inside that frame, so each sampling frame's work time
  # and the interval after it include it (the report says so).
  class MemorySampler
    EVERY_MS     = 10_000.0
    SAMPLE_LIMIT =      720

    getter list_of_memory_samples : Array(MemorySample) = Array(MemorySample).new(SAMPLE_LIMIT)
    getter sampling_frame_count : Int32 = 0
    @next_sample_at_ms : Float64 = EVERY_MS

    def sample_when_due(elapsed_ms : Float64) : Nil
      return if elapsed_ms < @next_sample_at_ms || list_of_memory_samples.size >= SAMPLE_LIMIT
      @next_sample_at_ms += EVERY_MS
      @sampling_frame_count += 1
      GC.collect
      stats = GC.stats
      resident_kib = LibGameShell.game_shell_resident_bytes // 1024
      list_of_memory_samples << MemorySample.new(elapsed_ms.round, stats.heap_size - stats.free_bytes, stats.heap_size, resident_kib)
    end
  end
end

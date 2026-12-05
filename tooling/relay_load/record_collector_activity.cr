# Records what the garbage collector does inside a relay under load, for
# measurement builds only: compile the relay through
# relay_with_collector_record.cr and name a file in RELAY_COLLECTOR_RECORD.
#
# Once a second it appends one JSON line: the monotonic time, `GC.stats`
# (heap, free, total bytes allocated since start), the collection count, the
# process's CPU ticks and resident memory, and every collector event since
# the last line (`GC_set_on_collection_event`), each with its monotonic time
# in nanoseconds. A stop-the-world pause runs from `pre_stop_world` to
# `post_start_world`; a whole collection from `start` to `end`.
#
# The event hook writes into a fixed buffer allocated before the first
# collection, so it never allocates while the collector holds its lock.
{% unless flag?(:gc_none) %}
  lib LibRecordCollectorActivity
    fun get_gc_no = GC_get_gc_no : LibC::ULong
  end
{% end %}

module RelayLoad
  class RecordCollectorActivity
    EVENT_CAPACITY      = 1 << 16
    LIST_OF_EVENT_NAMES = %w[start mark_start mark_end reclaim_start reclaim_end end
      pre_stop_world post_stop_world pre_start_world post_start_world
      thread_suspended thread_unsuspended]

    @@list_of_event_codes = Pointer(Int32).null
    @@list_of_event_times = Pointer(Int64).null
    @@events_recorded = 0_i64

    def initialize(@record_path : String, @interval : Time::Span = 1.second)
    end

    # Installs the event hook and starts the sampling fiber; returns at once.
    def perform : Nil
      {% unless flag?(:gc_none) %}
        @@list_of_event_codes = Pointer(Int32).malloc(EVENT_CAPACITY)
        @@list_of_event_times = Pointer(Int64).malloc(EVENT_CAPACITY)
        LibGC.set_on_collection_event(->(event : LibGC::EventType) {
          slot = RecordCollectorActivity.events_recorded % EVENT_CAPACITY
          RecordCollectorActivity.store_event(slot, event.value.to_i32, RecordCollectorActivity.monotonic_nanoseconds)
        })
      {% end %}
      file = File.open(@record_path, "a")
      spawn(name: "record collector activity") { sample_every_interval(file) }
    end

    # CLOCK_MONOTONIC in nanoseconds, read without allocating.
    protected def self.monotonic_nanoseconds : Int64
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out time)
      time.tv_sec.to_i64 * 1_000_000_000 + time.tv_nsec.to_i64
    end

    protected def self.events_recorded : Int64
      @@events_recorded
    end

    protected def self.store_event(slot : Int64, event : Int32, nanoseconds : Int64) : Nil
      @@list_of_event_codes[slot] = event
      @@list_of_event_times[slot] = nanoseconds
      @@events_recorded += 1
    end

    private def sample_every_interval(file : File) : Nil
      events_written = 0_i64
      loop do
        sleep @interval
        events_written = write_sample(file, events_written)
      end
    end

    private def write_sample(file : File, events_written : Int64) : Int64
      stats = GC.stats
      events_now = @@events_recorded
      first_event = Math.max(events_written, events_now - EVENT_CAPACITY)
      ticks = cpu_ticks
      line = JSON.build do |json|
        json.object do
          json.field "ns", RecordCollectorActivity.monotonic_nanoseconds
          json.field "unix_ms", Time.utc.to_unix_ms
          json.field "heap_size", stats.heap_size
          json.field "free_bytes", stats.free_bytes
          json.field "unmapped_bytes", stats.unmapped_bytes
          json.field "bytes_since_gc", stats.bytes_since_gc
          json.field "total_bytes", stats.total_bytes
          {% unless flag?(:gc_none) %}
            json.field "gc_no", LibRecordCollectorActivity.get_gc_no
          {% end %}
          json.field "utime_ticks", ticks[0]
          json.field "stime_ticks", ticks[1]
          json.field "rss_kib", resident_kib
          json.field "events_lost", first_event - events_written
          json.field "list_of_events" do
            json.array do
              (first_event...events_now).each do |index|
                slot = index % EVENT_CAPACITY
                json.array do
                  json.string LIST_OF_EVENT_NAMES[@@list_of_event_codes[slot]]? || "unknown"
                  json.number @@list_of_event_times[slot]
                end
              end
            end
          end
        end
      end
      file.puts line
      file.flush
      events_now
    end

    # utime and stime from /proc/self/stat (fields 14 and 15), in clock ticks.
    private def cpu_ticks : {Int64, Int64}
      stat = File.read("/proc/self/stat")
      list_of_fields = stat[(stat.rindex(')') || 0) + 2..].split(' ')
      {list_of_fields[11].to_i64, list_of_fields[12].to_i64}
    rescue File::Error
      {0_i64, 0_i64}
    end

    private def resident_kib : Int64
      File.each_line("/proc/self/status") do |line|
        return line.split[1].to_i64 if line.starts_with?("VmRSS:")
      end
      0_i64
    rescue File::Error
      0_i64
    end
  end
end

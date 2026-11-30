module AmberGameKit::Relay
  # One `rtc_open_time` body from a guest or TV screen: how long its direct
  # link to the host took to open, from the first offer to both channels open.
  struct OpenTimeReport
    include JSON::Serializable

    getter path : String = ""
    getter ms : Int64 = -1_i64
  end

  # How long direct links took to open, per path, as the screens report it,
  # so production can confirm that links open direct first and how fast. A
  # small fixed histogram keeps the memory flat; health shows each path's
  # count and the bucket bounds its p50 and p95 fall in.
  class OpenTimeHistogram
    LIST_OF_BUCKET_UPPER_MS = [100, 250, 500, 1000, 1500, 2000, 3000, 4000, 6000, 10_000]
    # A report past this is a clock jump or a made-up figure, not a link.
    LONGEST_BELIEVABLE_MS = 60_000

    def initialize
      @count_by_bucket_by_path = {
        ConnectionPath::Direct => Array(Int64).new(LIST_OF_BUCKET_UPPER_MS.size + 1, 0_i64),
        ConnectionPath::Turn   => Array(Int64).new(LIST_OF_BUCKET_UPPER_MS.size + 1, 0_i64),
      }
    end

    # Counts one link; false when the path or the time is not believable.
    def record(path : ConnectionPath, ms : Int64) : Bool
      counts = @count_by_bucket_by_path[path]?
      return false unless counts && ms >= 0 && ms <= LONGEST_BELIEVABLE_MS
      bucket = LIST_OF_BUCKET_UPPER_MS.index { |upper_ms| ms <= upper_ms } || LIST_OF_BUCKET_UPPER_MS.size
      counts[bucket] += 1
      true
    end

    def count(path : ConnectionPath) : Int64
      counts = @count_by_bucket_by_path[path]?
      counts ? counts.sum : 0_i64
    end

    # The bucket bound that `fraction` of the path's links opened within,
    # such as "<=250 ms"; nil before any link.
    def quantile_bound(path : ConnectionPath, fraction : Float64) : String?
      counts = @count_by_bucket_by_path[path]?
      return nil unless counts
      total = counts.sum
      return nil if total.zero?
      wanted = (total * fraction).ceil.to_i64
      running = 0_i64
      counts.each_with_index do |bucket_count, bucket|
        running += bucket_count
        next if running < wanted
        upper_ms = LIST_OF_BUCKET_UPPER_MS[bucket]?
        return upper_ms ? "<=#{upper_ms} ms" : ">#{LIST_OF_BUCKET_UPPER_MS.last} ms"
      end
      nil
    end

    # "direct links opened 3 (p50 <=100 ms, p95 <=250 ms), TURN links opened 0"
    def text : String
      {ConnectionPath::Direct => "direct", ConnectionPath::Turn => "TURN"}.map do |path, name|
        median = quantile_bound(path, 0.5)
        high = quantile_bound(path, 0.95)
        figures = median && high ? " (p50 #{median}, p95 #{high})" : ""
        "#{name} links opened #{count(path)}#{figures}"
      end.join(", ")
    end
  end
end

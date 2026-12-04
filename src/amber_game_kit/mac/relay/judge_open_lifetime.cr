module AmberGameKit::Mac
  # When an opened socket closes, then its lifetime is judged as the page's
  # `judgeOpenLifetime` does: a socket that stayed open resets the backoff;
  # one that closed within SHORT_LIVED_OPEN_MS counts against its route, and
  # SHORT_LIVED_OPENS_BEFORE_DEMOTION of them demote a route with a fallback.
  struct JudgeOpenLifetime
    SHORT_LIVED_OPEN_MS               = 10_000.0
    SHORT_LIVED_OPENS_BEFORE_DEMOTION =        2

    # The route's short-lived count after this judgment.
    getter short_lived_open_count : Int32

    def initialize(@lived_ms : Float64, @short_lived_open_count : Int32, @has_fallback : Bool)
    end

    def perform : OpenLifetimeVerdict
      if @lived_ms >= SHORT_LIVED_OPEN_MS
        @short_lived_open_count = 0
        return OpenLifetimeVerdict::LongLived
      end
      @short_lived_open_count += 1
      return OpenLifetimeVerdict::ShortLived unless @short_lived_open_count >= SHORT_LIVED_OPENS_BEFORE_DEMOTION && @has_fallback
      @short_lived_open_count = 0
      OpenLifetimeVerdict::Demoted
    end
  end
end

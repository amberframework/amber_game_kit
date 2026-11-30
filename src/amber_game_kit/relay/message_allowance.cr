module AmberGameKit::Relay
  # What happens to one incoming message under its socket's rate limit.
  enum MessageVerdict
    Accepted
    Dropped
    CloseSocket
  end

  # How many messages one socket may still send right now: a bucket that
  # refills at `messages_per_second` up to `message_burst`. Messages past it
  # are dropped, and a socket that keeps flooding is closed.
  class MessageAllowance
    @tokens : Float64
    @refilled_at : Time::Instant
    @abuse_window_started_at : Time::Instant
    @dropped_in_abuse_window = 0

    def initialize(@game_limits : GameLimits, now : Time::Instant = Time.instant)
      @tokens = @game_limits.message_burst.to_f
      @refilled_at = now
      @abuse_window_started_at = now
    end

    def judge_message(now : Time::Instant = Time.instant) : MessageVerdict
      refill(now)
      if @tokens >= 1.0
        @tokens -= 1.0
        return MessageVerdict::Accepted
      end
      if now - @abuse_window_started_at > @game_limits.abuse_window_seconds.seconds
        @abuse_window_started_at = now
        @dropped_in_abuse_window = 0
      end
      @dropped_in_abuse_window += 1
      @dropped_in_abuse_window > @game_limits.dropped_messages_before_close ? MessageVerdict::CloseSocket : MessageVerdict::Dropped
    end

    private def refill(now : Time::Instant) : Nil
      earned = (now - @refilled_at).total_seconds * @game_limits.messages_per_second
      @tokens = Math.min(@game_limits.message_burst.to_f, @tokens + earned)
      @refilled_at = now
    end
  end
end

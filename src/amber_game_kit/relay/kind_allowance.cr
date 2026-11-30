module AmberGameKit::Relay
  # How many messages of one kind a phone (or a room) may still send: a
  # bucket that starts full at the kind's `burst` and refills at its
  # `messages_per_second`. A kind with 0 per second never refills.
  class KindAllowance
    @tokens : Float64
    @refilled_at : Time::Instant

    def initialize(@kind : MessageKind, now : Time::Instant)
      @tokens = @kind.burst.to_f
      @refilled_at = now
    end

    # Spends one message; false when the allowance is used up.
    def spend?(now : Time::Instant) : Bool
      earned = (now - @refilled_at).total_seconds * @kind.messages_per_second
      @tokens = Math.min(@kind.burst.to_f, @tokens + earned)
      @refilled_at = now
      return false if @tokens < 1.0
      @tokens -= 1.0
      true
    end
  end
end

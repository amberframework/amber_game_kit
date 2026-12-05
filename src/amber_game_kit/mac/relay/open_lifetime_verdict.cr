module AmberGameKit::Mac
  # What `JudgeOpenLifetime` decided about a socket that opened and closed.
  enum OpenLifetimeVerdict
    # It stayed open long enough: the backoff resets.
    LongLived
    # It closed within SHORT_LIVED_OPEN_MS: it counts against its route.
    ShortLived
    # Its route had too many short-lived opens: the next route is remembered.
    Demoted
  end
end

module AmberGameKit::Mac
  # Why the link let go of a socket; the value is the close code it sends.
  enum AbandonReason
    # The link stopped (leave room, seat moved, quit).
    Stopped = 1000
    # The shim's text queue overflowed (the shim closes with this code itself).
    Overflow = 4900
    # A ping got no pong within PONG_TIMEOUT_MS.
    PingTimeout = 4901
    # A ping after a system wake got no pong.
    Wake = 4902
    # The TLS route did not open in time; the next route is tried.
    Fallback = 4903
  end
end

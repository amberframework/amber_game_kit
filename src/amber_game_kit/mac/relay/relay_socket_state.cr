module AmberGameKit::Mac
  # Where a relay socket stands, as the shim's `GameShellRelayState` says.
  enum RelaySocketState
    Closed     = 0
    Connecting = 1
    Open       = 2
    Closing    = 3
  end
end

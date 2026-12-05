module AmberGameKit::Mac
  # Where the relay link stands, for the HUD and the room report.
  enum RelayLinkState
    Idle
    Connecting
    Online
    Offline
    WaitingForHost
    SeatMoved
    Stopped
  end
end

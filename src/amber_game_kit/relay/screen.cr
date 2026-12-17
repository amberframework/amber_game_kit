module AmberGameKit::Relay
  # What the relay keeps for every screen in a room, seated phone (`Seat`)
  # or watcher (`Watcher`) alike: its socket, how it reaches the host, when
  # its TURN credentials were minted, and its own allowance for each message
  # kind. An including type sets `@socket` and `@credentials_minted_at` in
  # its `initialize`.
  module Screen
    getter socket : HTTP::WebSocket
    # How this screen reaches the host, as it last reported in `rtc_status`.
    property connection_path : ConnectionPath = ConnectionPath::RelayOnly
    # When this screen last got TURN credentials, so they are renewed before they lapse.
    property credentials_minted_at : Time::Instant
    @kind_allowance_by_name = {} of String => KindAllowance

    # This screen's own allowance for *kind*, made the first time it is asked for.
    def kind_allowance(kind : MessageKind, now : Time::Instant) : KindAllowance
      @kind_allowance_by_name[kind.name] ||= KindAllowance.new(kind, now)
    end

    # True when the relay itself must send this screen worlds and positions.
    def relay_feeds? : Bool
      !connection_path.data_channel?
    end
  end
end

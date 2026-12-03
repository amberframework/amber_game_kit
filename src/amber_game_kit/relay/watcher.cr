module AmberGameKit::Relay
  # One screen watching a room without a seat: a TV showing the game. The
  # relay names it (`Registry::WATCHER_ID_PREFIX` and random hex), feeds it
  # worlds and positions as it feeds a guest, and lets it trade
  # `direct_link_signal` messages with the host. A watcher never counts as a
  # player: it holds no seat, keeps no room open, never takes the host role
  # and sends no game kinds. Lives only in memory.
  class Watcher
    getter watcher_identifier : String
    getter socket : HTTP::WebSocket
    getter watched_at : Time::Instant
    # How this screen reaches the host, as it last reported in `rtc_status`.
    property connection_path : ConnectionPath = ConnectionPath::RelayOnly
    # When this screen last got TURN credentials, so they are renewed before they lapse.
    property credentials_minted_at : Time::Instant
    @kind_allowance_by_name = {} of String => KindAllowance

    def initialize(@watcher_identifier : String, @socket : HTTP::WebSocket, @watched_at : Time::Instant)
      @credentials_minted_at = @watched_at
    end

    def kind_allowance(kind : MessageKind, now : Time::Instant) : KindAllowance
      @kind_allowance_by_name[kind.name] ||= KindAllowance.new(kind, now)
    end

    # True when the relay itself must send this screen worlds and positions.
    def relay_feeds? : Bool
      !connection_path.data_channel?
    end
  end
end

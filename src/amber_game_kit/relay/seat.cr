module AmberGameKit::Relay
  # One phone seated in a room: its player id, its socket, how it reaches the
  # host, and its own allowance for each message kind. Lives only in memory.
  class Seat
    getter player_id : String
    getter socket : HTTP::WebSocket
    getter seated_at : Time::Instant
    # True when the phone showed a seat token this room issued for this player.
    getter? seat_proven : Bool
    # How this phone reaches the host, as it last reported in `rtc_status`.
    property connection_path : ConnectionPath = ConnectionPath::RelayOnly
    # When this phone last got TURN credentials, so they are renewed before they lapse.
    property credentials_minted_at : Time::Instant
    @kind_allowance_by_name = {} of String => KindAllowance

    def initialize(@player_id : String, @socket : HTTP::WebSocket, @seated_at : Time::Instant, @seat_proven : Bool = false)
      @credentials_minted_at = @seated_at
    end

    def kind_allowance(kind : MessageKind, now : Time::Instant) : KindAllowance
      @kind_allowance_by_name[kind.name] ||= KindAllowance.new(kind, now)
    end

    # True when the relay itself must send this phone worlds and positions.
    def relay_feeds? : Bool
      !connection_path.data_channel?
    end
  end
end

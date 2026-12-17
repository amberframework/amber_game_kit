module AmberGameKit::Relay
  # One phone seated in a room: its player id and when it sat down, with
  # the state every screen keeps (`Screen`). Lives only in memory.
  class Seat
    include Screen

    getter player_id : String
    getter seated_at : Time::Instant
    # True when the phone showed a seat token this room issued for this player.
    getter? seat_proven : Bool

    def initialize(@player_id : String, @socket : HTTP::WebSocket, @seated_at : Time::Instant, @seat_proven : Bool = false)
      @credentials_minted_at = @seated_at
    end
  end
end

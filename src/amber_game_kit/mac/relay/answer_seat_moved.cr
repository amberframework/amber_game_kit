module AmberGameKit::Mac
  # When this Mac's player sat down on another screen (`seat_moved` from the
  # current socket; the relay link has already stopped), then the Mac holds
  # no role and says the game is open elsewhere.
  struct AnswerSeatMoved
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.stop_for_seat_moved
    end
  end
end

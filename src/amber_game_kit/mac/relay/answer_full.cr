module AmberGameKit::Mac
  # When the room has no free seat (`full`), then the Mac says so.
  struct AnswerFull
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.show_status("That room is full")
    end
  end
end

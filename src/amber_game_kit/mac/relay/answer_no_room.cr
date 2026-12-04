module AmberGameKit::Mac
  # When the relay has no room under the code (`no_room`, after any wait for
  # the host), then the Mac asks for a new invite.
  struct AnswerNoRoom
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.show_status("No room #{@room_link.code}; ask for a new invite")
    end
  end
end

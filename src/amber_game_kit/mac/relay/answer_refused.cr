module AmberGameKit::Mac
  # When the relay refuses what this Mac sent (`refused`), then the Mac shows
  # the relay's reason.
  struct AnswerRefused
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.show_status("The relay refused: #{@envelope.body}")
    end
  end
end

module AmberGameKit::Mac
  # When the relay reissues the host's reopen token (`reopen_token`), then it
  # is kept and written.
  struct AnswerReopenToken
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.keep_tokens(reopen_token: @envelope.reopen_token)
    end
  end
end

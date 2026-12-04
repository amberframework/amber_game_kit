module AmberGameKit::Mac
  # When the host's world arrives (`snapshot`), then a guest draws it; an
  # unreadable world is refused and the guest keeps the one it had.
  struct AnswerSnapshot
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      return unless @room_link.role.guest?
      @room_link.take_guest_snapshot(@envelope.kind, @envelope.body, @now_ms)
    end
  end
end

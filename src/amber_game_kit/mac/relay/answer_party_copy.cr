module AmberGameKit::Mac
  # When the host shares its save (`party_copy`), then a guest keeps the
  # newest copy of the room's world, so a promotion continues its history. A
  # body that is no SaveEnvelope, or whose world does not match its sha256,
  # is refused; a copy of another world is passed over, as on the page.
  struct AnswerPartyCopy
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      return unless @room_link.role.guest?
      save_envelope = ParseBody(Saves::SaveEnvelope).new(@envelope.body).perform
      unless save_envelope
        @room_link.count_refused(@envelope.kind, "the body is no SaveEnvelope")
        return
      end
      unless save_envelope.world_matches_its_digest?
        @room_link.count_refused(@envelope.kind, "the world does not match its sha256")
        return
      end
      return unless save_envelope.world_identifier == @room_link.world_identifier
      @room_link.keep_party_copy(save_envelope)
    end
  end
end

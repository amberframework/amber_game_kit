module AmberGameKit::Mac
  # When the relay link hands the room an envelope, then the answer for its
  # kind runs. Anything an answer raises is logged and counted in
  # `envelopes_refused_by_kind`, the envelope is dropped, and the link stays
  # open, so a malformed body never ends the game. Kinds the Mac does not
  # answer (copy exchange, watchers, `host_changed`, `webrtc`) are counted in
  # `envelopes_unanswered_by_kind`.
  struct AnswerRelayEnvelope
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      answer_by_kind
    rescue error : Exception
      @room_link.count_refused(@envelope.kind, "#{error.class}: #{error.message}")
    end

    private def answer_by_kind : Nil
      case @envelope.kind
      when "welcome"      then AnswerWelcome.new(@room_link, @envelope, @now_ms).perform
      when "role"         then AnswerRole.new(@room_link, @envelope, @now_ms).perform
      when "peer_joined"  then AnswerPeerJoined.new(@room_link, @envelope, @now_ms).perform
      when "peer_left"    then AnswerPeerLeft.new(@room_link, @envelope, @now_ms).perform
      when "snapshot"     then AnswerSnapshot.new(@room_link, @envelope, @now_ms).perform
      when "action"       then AnswerAction.new(@room_link, @envelope, @now_ms).perform
      when "party_copy"   then AnswerPartyCopy.new(@room_link, @envelope, @now_ms).perform
      when "reopen_token" then AnswerReopenToken.new(@room_link, @envelope, @now_ms).perform
      when "seat_moved"   then AnswerSeatMoved.new(@room_link, @envelope, @now_ms).perform
      when "no_room"      then AnswerNoRoom.new(@room_link, @envelope, @now_ms).perform
      when "full"         then AnswerFull.new(@room_link, @envelope, @now_ms).perform
      when "refused"      then AnswerRefused.new(@room_link, @envelope, @now_ms).perform
      else                     @room_link.count_unanswered(@envelope.kind)
      end
    end
  end
end

module AmberGameKit::Mac
  # When a guest's input arrives (`action`), then the host's game decides
  # which acts pass; a refused one is counted.
  struct AnswerAction
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      return unless @room_link.role.host?
      return if @room_link.room_game.apply_guest_action(@envelope.player_id, @envelope.body)
      @room_link.count_refused(@envelope.kind, "the game refused #{@envelope.player_id}'s action")
    end
  end
end

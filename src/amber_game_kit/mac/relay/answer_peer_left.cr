module AmberGameKit::Mac
  # When a player leaves (`peer_left`), then a host parks their player (the
  # rules' "leave").
  struct AnswerPeerLeft
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.park_players_who_left([@envelope.player_id]) if @room_link.role.host? && !@envelope.player_id.empty?
    end
  end
end

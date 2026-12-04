module AmberGameKit::Mac
  # When a player leaves (`peer_left`), then a host parks their car (the
  # rules' "leave").
  struct AnswerPeerLeft
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.remember_known_players([@envelope.player_id])
      @room_link.park_cars_of([@envelope.player_id]) if @room_link.role.host? && !@envelope.player_id.empty?
    end
  end
end

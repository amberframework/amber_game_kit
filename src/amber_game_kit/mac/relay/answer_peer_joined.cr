module AmberGameKit::Mac
  # When a player joins (`peer_joined`), then they are remembered as seated
  # and a host sends its world and a party copy at once.
  struct AnswerPeerJoined
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      @room_link.remember_seated_players([@envelope.player_id] + @envelope.list_of_player_ids)
      return unless @room_link.role.host?
      @room_link.keep_tokens
      @room_link.send_snapshot_now(@now_ms)
      @room_link.send_party_copy_now(@now_ms)
    end
  end
end

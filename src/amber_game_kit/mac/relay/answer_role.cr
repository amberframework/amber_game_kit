module AmberGameKit::Mac
  # When the relay hands this Mac the host role (`role`), then it adopts the
  # room's world from the envelope's body first, then its latest snapshot
  # (the page's `envelope.body || state.latestWorldBody`), parks the
  # players its world holds who are not seated, keeps the reopen token,
  # and sends the world.
  struct AnswerRole
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      adopted = adopt_the_rooms_world
      @room_link.take_code(@envelope.code)
      @room_link.park_players_not_seated([@room_link.player_identifier_in_room] + @envelope.list_of_player_ids)
      @room_link.keep_tokens(reopen_token: @envelope.reopen_token)
      @room_link.show_room_change
      @room_link.send_snapshot_now(@now_ms) if adopted
    end

    private def adopt_the_rooms_world : Bool
      world_json = @envelope.body.presence || @room_link.latest_world_body || @room_link.room_game.world_json
      @room_link.adopt_room_world(@envelope.kind, @envelope.world_identifier, world_json, @now_ms)
    end
  end
end

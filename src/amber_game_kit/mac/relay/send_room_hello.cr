module AmberGameKit::Mac
  # When the relay socket opens (and again while a guest waits for its
  # host), then the room's hello goes out as the page's `sendHello`: a guest
  # sends `join` with its seat token; a host sends `open` with its world, its
  # tokens and the players to reseat. `world_order` stays at the envelope's
  # default 0, as the page leaves it out.
  struct SendRoomHello
    def initialize(@room_link : RoomLink)
    end

    def perform : Bool
      return false if @room_link.role.none? || @room_link.stopped?
      @room_link.relay_link.send(@room_link.role.guest? ? join_envelope : open_envelope)
    end

    private def join_envelope : Relay::Envelope
      Relay::Envelope.new("join", code: @room_link.code, player_id: @room_link.player_identifier_in_room,
        seat_token: @room_link.seat_token)
    end

    private def open_envelope : Relay::Envelope
      room_game = @room_link.room_game
      list_of_player_identifiers = (@room_link.list_of_seated_player_identifiers + room_game.list_of_local_player_identifiers).uniq
      Relay::Envelope.new("open", code: @room_link.code, player_id: @room_link.player_identifier_in_room,
        world_identifier: room_game.world_identifier, reopen_token: @room_link.reopen_token,
        seat_token: @room_link.seat_token, body: room_game.world_json,
        list_of_player_ids: list_of_player_identifiers.last(RoomLink::MAX_RESEATED_PLAYER_IDENTIFIERS))
    end
  end
end

module AmberGameKit::Mac
  # When the relay seats this Mac (`welcome`), then, as the page's handler:
  # the role, code, world and tokens are taken; a host welcome for a world
  # this Mac did not open adopts it; a guest takes the body as its first
  # snapshot and sends its input so the host seats its player; a host parks
  # the players its world holds who are not seated and sends its world.
  struct AnswerWelcome
    def initialize(@room_link : RoomLink, @envelope : Relay::Envelope, @now_ms : Float64)
    end

    def perform : Nil
      role_before = @room_link.role
      @room_link.note_welcome(@envelope)
      world_ours_to_send = adopt_the_rooms_world_when_hosting_someone_elses(role_before)
      @room_link.take_role(@envelope.role == "host" ? RoomRole::Host : RoomRole::Guest)
      take_the_rooms_world_as_a_guest
      @room_link.take_code(@envelope.code)
      @room_link.keep_tokens(reopen_token: @envelope.reopen_token, seat_token: @envelope.seat_token)
      @room_link.show_room_change
      send_the_world_as_the_host(world_ours_to_send)
    end

    private def adopt_the_rooms_world_when_hosting_someone_elses(role_before : RoomRole) : Bool
      return true unless @envelope.role == "host"
      return true unless role_before.guest? || @envelope.world_identifier != @room_link.world_identifier
      world_json = @envelope.body.presence || @room_link.latest_world_body || @room_link.room_game.world_json
      @room_link.adopt_room_world(@envelope.kind, @envelope.world_identifier, world_json, @now_ms)
    end

    private def take_the_rooms_world_as_a_guest : Nil
      return unless @room_link.role.guest?
      @room_link.take_world_identifier(@envelope.world_identifier)
      @room_link.take_guest_snapshot(@envelope.kind, @envelope.body, @now_ms) unless @envelope.body.empty?
      @room_link.send_forced_input(@now_ms)
    end

    private def send_the_world_as_the_host(world_ours_to_send : Bool) : Nil
      return unless @room_link.role.host?
      @room_link.park_players_not_seated([@room_link.player_identifier_in_room] + @envelope.list_of_player_ids)
      @room_link.send_snapshot_now(@now_ms) if world_ours_to_send
    end
  end
end

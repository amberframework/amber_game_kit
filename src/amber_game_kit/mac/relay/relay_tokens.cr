module AmberGameKit::Mac
  # `relay_tokens.json` beside the save (design section 3): this Mac's player
  # identifier, the room it hosts, and its seats in rooms it joined. Kept
  # apart from `save.json` so the save stays a byte-compatible SaveEnvelope.
  struct RelayTokens
    include JSON::Serializable

    @[JSON::Field(key: "player_id")]
    getter player_identifier : String
    getter hosted_room : HostedRoom? = nil
    getter guest_seat_by_code : Hash(String, GuestSeat) = {} of String => GuestSeat
    getter last_code : String = ""

    def initialize(@player_identifier : String, @hosted_room : HostedRoom? = nil,
                   @guest_seat_by_code : Hash(String, GuestSeat) = {} of String => GuestSeat, @last_code : String = "")
    end

    def with_hosted_room(hosted_room : HostedRoom) : RelayTokens
      RelayTokens.new(@player_identifier, hosted_room, @guest_seat_by_code, hosted_room.code)
    end

    def with_guest_seat(code : String, guest_seat : GuestSeat) : RelayTokens
      guest_seat_by_code = @guest_seat_by_code.dup
      guest_seat_by_code[code] = guest_seat
      RelayTokens.new(@player_identifier, @hosted_room, guest_seat_by_code, code)
    end
  end
end

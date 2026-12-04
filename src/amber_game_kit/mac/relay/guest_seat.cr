module AmberGameKit::Mac
  # The seat this Mac keeps in a room it joined: the player identifier it
  # sits under and the relay's seat token (the page's `guest_seat` entry).
  struct GuestSeat
    include JSON::Serializable

    @[JSON::Field(key: "player_id")]
    getter player_identifier : String
    getter seat_token : String = ""
    # Unix milliseconds when the seat was kept.
    getter kept_at : Int64 = 0

    def initialize(@player_identifier : String, @seat_token : String, @kept_at : Int64)
    end
  end
end

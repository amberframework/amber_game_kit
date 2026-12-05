module AmberGameKit::Mac
  # The room this Mac hosts: its code, the relay's tokens for reopening it,
  # and who was seated, so a reopen keeps their seats.
  struct HostedRoom
    include JSON::Serializable

    getter code : String = ""
    getter reopen_token : String = ""
    getter seat_token : String = ""
    @[JSON::Field(key: "list_of_seated_player_ids")]
    getter list_of_seated_player_identifiers : Array(String) = [] of String

    def initialize(@code : String, @reopen_token : String, @seat_token : String,
                   @list_of_seated_player_identifiers : Array(String))
    end
  end
end

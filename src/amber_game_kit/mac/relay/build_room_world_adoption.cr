module AmberGameKit::Mac
  # When this Mac takes over a room's world, then the game is handed a
  # `Bridge::RoomWorldAdoption` of the room's world identifier, the world it
  # adopts, and the last party copy this Mac kept. The bridge type is read
  # only from JSON (the page fills it), so it is made through its own fields.
  struct BuildRoomWorldAdoption
    # The fields of `Bridge::RoomWorldAdoption`, written as the page writes them.
    private struct AdoptionFields
      include JSON::Serializable

      getter world_identifier : String
      getter world_json : String
      @[JSON::Field(emit_null: false)]
      getter party_copy : Saves::SaveEnvelope?

      def initialize(@world_identifier : String, @world_json : String, @party_copy : Saves::SaveEnvelope?)
      end
    end

    def initialize(@world_identifier : String, @world_json : String, @party_copy : Saves::SaveEnvelope?)
    end

    def perform : Bridge::RoomWorldAdoption
      fields = AdoptionFields.new(@world_identifier, @world_json, @party_copy)
      Bridge::RoomWorldAdoption.from_json(fields.to_json)
    end
  end
end

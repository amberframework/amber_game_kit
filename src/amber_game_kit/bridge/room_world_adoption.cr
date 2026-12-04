require "json"

module AmberGameKit::Bridge
  # What the page puts in the input buffer for `_adopt_room_world` when its
  # phone is promoted to host: the room's world id (from the relay's `role`
  # message), the latest world the relay kept, and the last `party_copy` this
  # phone received, if any.
  struct RoomWorldAdoption
    include JSON::Serializable

    getter world_identifier : String
    getter world_json : String
    getter party_copy : Saves::SaveEnvelope? = nil

    # The Mac builds one from the room's world and its last party copy.
    def initialize(@world_identifier : String, @world_json : String, @party_copy : Saves::SaveEnvelope? = nil)
    end
  end

  # What `_adopt_room_world` answers.
  enum AdoptionOutcome
    # Nothing changed: the world JSON or the world id could not be read.
    Refused = 0
    # The world id, change count and hosting stints came from the party copy,
    # plus a new stint for this phone.
    FromPartyCopy = 1
    # No party copy of this world: the world id is the room's, counting from
    # 0 changes with one new stint for this phone.
    FromRoomWorldOnly = 2
  end
end

require "json"

module AmberGameKit::Saves
  # A saved world and the history that lets two copies be compared. No save
  # carries names, addresses or tokens.
  struct SaveEnvelope
    include JSON::Serializable

    KIT_FORMAT_VERSION = 1

    getter kit_format_version : Int32 = KIT_FORMAT_VERSION
    getter game_identifier : String
    getter game_format_version : Int32
    getter room_code : String
    # Random 128-bit id (32 hex characters) made when the world is first
    # created; shared by every copy of this world.
    getter world_identifier : String
    # Goes up by one on every applied change.
    getter change_count : Int64
    getter list_of_hosting_stints : Array(HostingStint)
    getter written_at_unix_ms : Int64
    getter world_sha256 : String
    getter world_json : String

    def initialize(@game_identifier : String, @game_format_version : Int32, @room_code : String, @world_identifier : String,
                   @change_count : Int64, @list_of_hosting_stints : Array(HostingStint), @written_at_unix_ms : Int64,
                   @world_json : String, @world_sha256 : String = Sha256.hexdigest(world_json), @kit_format_version : Int32 = KIT_FORMAT_VERSION)
    end

    def world_matches_its_digest? : Bool
      Sha256.hexdigest(world_json) == world_sha256
    end
  end
end

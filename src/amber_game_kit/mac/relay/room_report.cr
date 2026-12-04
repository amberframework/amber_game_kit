module AmberGameKit::Mac
  # The `--room-report` JSON, rewritten on every room change (design
  # sections 4 and 7): what the co-op playtest checks.
  struct RoomReport
    include JSON::Serializable

    getter role : String
    getter code : String
    getter join_url : String
    @[JSON::Field(key: "player_id")]
    getter player_identifier : String
    @[JSON::Field(key: "list_of_player_ids_in_world")]
    getter list_of_player_identifiers_in_world : Array(String)
    getter invite_still_path : String?
    getter qr_rectangle : RecordingRectangle?
    getter module_count : Int32
    getter tls_minimum_version : Int32
    getter negotiated_tls_version : Int32
    getter snapshots_received : Int32
    getter envelopes_refused_by_kind : Hash(String, Int32)

    def initialize(*, @role : String, @code : String, @join_url : String, @player_identifier : String,
                   @list_of_player_identifiers_in_world : Array(String), @invite_still_path : String?,
                   @qr_rectangle : RecordingRectangle?, @module_count : Int32, @tls_minimum_version : Int32,
                   @negotiated_tls_version : Int32, @snapshots_received : Int32,
                   @envelopes_refused_by_kind : Hash(String, Int32))
    end
  end
end

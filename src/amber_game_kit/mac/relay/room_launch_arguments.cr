module AmberGameKit::Mac
  # What the room launch arguments asked for (design section 4).
  record RoomLaunchArguments,
    wants_to_host_room : Bool = false,
    # A whole room code, from `--join CODE_OR_LINK` through `Invite::ReadJoinCode`.
    join_code : String? = nil,
    # The `--join` text, kept when ReadJoinCode refused it, for the log.
    refused_join_text : String? = nil,
    # `--relay-url wss://...`: the one route, for testing.
    forced_relay_url : String? = nil,
    refused_relay_url : String? = nil,
    room_report_path : Path? = nil do
    def wants_to_host_room? : Bool
      wants_to_host_room
    end
  end
end

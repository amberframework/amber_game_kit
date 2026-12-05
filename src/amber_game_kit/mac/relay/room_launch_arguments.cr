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
    room_report_path : Path? = nil,
    # `--relay-trust-anchor PATH` in a `--playtest` run: the one authority
    # the relay sockets trust (`ShellRelaySocketOpener`).
    relay_trust_anchor_path : Path? = nil,
    # The `--relay-trust-anchor` text of a run without `--playtest`, which
    # keeps the system trust; kept for the log.
    refused_relay_trust_anchor : String? = nil do
    def wants_to_host_room? : Bool
      wants_to_host_room
    end
  end
end

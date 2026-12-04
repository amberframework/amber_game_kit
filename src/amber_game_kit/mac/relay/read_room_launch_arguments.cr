module AmberGameKit::Mac
  # When the app launches, then the room arguments are read from its
  # arguments: `--host-room`, `--join CODE_OR_LINK`, `--relay-url wss://...`
  # and `--room-report PATH`. Every other argument (GK8's `--playtest`,
  # `--record`, `--report`, `--save-root`, `--coop-playtest`) belongs to
  # another reader and is passed over.
  struct ReadRoomLaunchArguments
    SECURE_WEBSOCKET_PREFIX = "wss://"

    def initialize(@list_of_arguments : Array(String))
    end

    def perform : RoomLaunchArguments
      join_code = read_join_code
      forced_relay_url = read_forced_relay_url
      report_text = value_after("--room-report")
      RoomLaunchArguments.new(
        wants_to_host_room: @list_of_arguments.includes?("--host-room"),
        join_code: join_code,
        refused_join_text: join_code ? nil : value_after("--join"),
        forced_relay_url: forced_relay_url,
        refused_relay_url: forced_relay_url ? nil : value_after("--relay-url"),
        room_report_path: report_text ? Path.new(report_text) : nil)
    end

    private def read_join_code : String?
      text = value_after("--join")
      return nil unless text
      Invite::ReadJoinCode.new(text).perform
    end

    # Only a secure WebSocket URL; the shim refuses anything else anyway.
    private def read_forced_relay_url : String?
      text = value_after("--relay-url")
      return nil unless text && text.starts_with?(SECURE_WEBSOCKET_PREFIX) && text.size > SECURE_WEBSOCKET_PREFIX.size
      text
    end

    private def value_after(flag : String) : String?
      index = @list_of_arguments.index(flag)
      return nil unless index
      @list_of_arguments[index + 1]?
    end
  end
end

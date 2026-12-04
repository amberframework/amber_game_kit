module AmberGameKit::Mac
  # When the player picks from the Room menu (or confirms the join sheet),
  # then the room link hosts, joins or leaves. A join text that is not a
  # whole room code, or a link carrying one, sends nothing and shows "That
  # is not a room code". Show Invite is the game's to answer, since the
  # invite panel sits in the game's own picture: `perform` hands it back.
  struct AnswerRoomMenu
    JOIN_TEXT_CAPACITY = 4096

    def initialize(@room_link : RoomLink, @now_ms : Float64)
    end

    # The choices taken this frame that are the game's to answer (ToggleInvite).
    def perform : Array(LibGameShell::RoomCommand)
      list_of_game_commands = [] of LibGameShell::RoomCommand
      loop do
        command = LibGameShell::RoomCommand.from_value?(LibGameShell.game_shell_take_room_command)
        break if command.nil? || command.none?
        if command.host?
          @room_link.host_room(@now_ms)
        elsif command.join?
          join_from_sheet
        elsif command.leave?
          @room_link.leave_room
        else
          list_of_game_commands << command
        end
      end
      list_of_game_commands
    end

    private def join_from_sheet : Nil
      buffer = Bytes.new(JOIN_TEXT_CAPACITY)
      length = LibGameShell.game_shell_take_join_text(buffer.to_unsafe, buffer.size)
      code = length > 0 ? Invite::ReadJoinCode.new(String.new(buffer[0, length])).perform : nil
      if code
        @room_link.join_room(code, @now_ms)
      else
        @room_link.show_status("That is not a room code")
      end
    end
  end
end

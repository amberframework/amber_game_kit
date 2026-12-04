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

  # When the invite shows or hides, then the shim draws the join link, the
  # code and its QR code in the game's panel (world units). Answers the
  # module count, 0 while hidden, for the room report.
  struct ShowRoomInvite
    def initialize(@join_url : String, @code : String, @panel : LibGameShell::Rect, @is_shown : Bool)
    end

    def perform : Int32
      unless @is_shown
        LibGameShell.game_shell_set_invite(@join_url, @code, Pointer(UInt8).null, 0, pointerof(@panel), 0)
        return 0
      end
      modules = PackQrModules.new(Invite::MakeQrModules.new(@join_url).perform).perform
      module_count = PackQrModules.side_of(modules)
      LibGameShell.game_shell_set_invite(@join_url, @code, modules.to_unsafe, module_count, pointerof(@panel), 1)
      module_count
    end
  end
end

module AmberGameKit::Mac
  # When the QR code goes to the shim, then its rows become one byte per
  # module, row-major, 1 dark, as `game_shell_set_invite` reads them.
  struct PackQrModules
    def initialize(@list_of_rows : Array(Array(Bool)))
    end

    def perform : Bytes
      module_count = @list_of_rows.size
      modules = Bytes.new(module_count * module_count)
      @list_of_rows.each_with_index do |row, row_index|
        row.each_with_index { |is_dark, column| modules[row_index * module_count + column] = is_dark ? 1_u8 : 0_u8 }
      end
      modules
    end

    def self.side_of(modules : Bytes) : Int32
      Math.isqrt(modules.size)
    end
  end
end

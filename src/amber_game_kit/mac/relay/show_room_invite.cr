module AmberGameKit::Mac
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

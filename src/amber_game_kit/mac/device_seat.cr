module AmberGameKit::Mac
  # Which device controls which player: the keyboard plays as the keyboard
  # player (this Mac's relay player identifier in a room, "mac-keyboard"
  # otherwise) and controller slot n as `<keyboard player>.p<n + 1>`
  # (mac-design.md section 7). A relay player identifier is 1 to 32 of
  # `[a-z0-9-]`, so no phone can take a pad's identifier: the `.` in
  # PAD_PLAYER_SEPARATOR is one a relay identifier never holds. A seat's
  # player joins the world on its first input, so a person alone with a pad
  # gets one player.
  struct DeviceSeat
    KEYBOARD_PLAYER      = "mac-keyboard"
    PAD_PLAYER_SEPARATOR = ".p"

    getter player_identifier : String
    # -1 for the keyboard, else the controller slot.
    getter controller_slot : Int32

    def initialize(@player_identifier : String, @controller_slot : Int32)
    end

    def keyboard? : Bool
      controller_slot < 0
    end

    # The player controller *slot* plays as, beside *keyboard_player*.
    def self.controller_player(slot : Int32, keyboard_player : String = KEYBOARD_PLAYER) : String
      "#{keyboard_player}#{PAD_PLAYER_SEPARATOR}#{slot + 1}"
    end

    # True for *keyboard_player* and every pad player beside it, seated now
    # or not (a pad that went away leaves its player in the world).
    def self.played_on_this_mac?(player_identifier : String, keyboard_player : String = KEYBOARD_PLAYER) : Bool
      player_identifier == keyboard_player || player_identifier.starts_with?("#{keyboard_player}#{PAD_PLAYER_SEPARATOR}")
    end
  end

  # When a frame's devices are known, then the keyboard and every connected
  # controller get a seat, the pads named after *keyboard_player* (a game in
  # a room passes `RoomLink#player_identifier_in_room`).
  struct SeatMacDevices
    def initialize(@list_of_connected_slots : Array(Int32), @keyboard_player : String = DeviceSeat::KEYBOARD_PLAYER)
    end

    def perform : Array(DeviceSeat)
      [DeviceSeat.new(@keyboard_player, -1)] +
        @list_of_connected_slots.sort.map { |slot| DeviceSeat.new(DeviceSeat.controller_player(slot, @keyboard_player), slot) }
    end
  end
end

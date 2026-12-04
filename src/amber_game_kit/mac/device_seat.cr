module AmberGameKit::Mac
  # Which device drives which player: the keyboard is the player
  # "mac-keyboard" and each controller slot the player "mac-pad-<slot + 1>"
  # (mac-design.md section 7). A seat's car joins the world on its player's
  # first input, so a person alone with a pad gets one car.
  struct DeviceSeat
    KEYBOARD_PLAYER = "mac-keyboard"

    getter player_identifier : String
    # -1 for the keyboard, else the controller slot.
    getter controller_slot : Int32

    def initialize(@player_identifier : String, @controller_slot : Int32)
    end

    def keyboard? : Bool
      controller_slot < 0
    end

    def self.controller_player(slot : Int32) : String
      "mac-pad-#{slot + 1}"
    end
  end

  # When a frame's devices are known, then the keyboard and every connected controller get a seat.
  struct SeatMacDevices
    def initialize(@list_of_connected_slots : Array(Int32))
    end

    def perform : Array(DeviceSeat)
      [DeviceSeat.new(DeviceSeat::KEYBOARD_PLAYER, -1)] +
        @list_of_connected_slots.sort.map { |slot| DeviceSeat.new(DeviceSeat.controller_player(slot), slot) }
    end
  end
end

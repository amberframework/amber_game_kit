module AmberGameKit::Relay
  # When the host's phone leaves, the next seated phone (in join order)
  # takes the host role with the latest world the relay kept, so play goes
  # on. Every direct link ran to the old host, so each phone goes back to
  # the relay until its link to the new host reports in.
  #
  # Returns the new host's seat, or nil when *leaving_seat* did not host or
  # nobody else is seated (the room then waits, hostless, for its grace
  # period). The registry hands the new host its reopen token and tells the
  # room.
  class HandHostRoleToNextScreen
    def initialize(@room : Room, @leaving_seat : Seat)
    end

    def perform : Seat?
      return nil unless @room.host_player_id == @leaving_seat.player_id
      next_seat = @room.list_of_seats.find { |seat| seat != @leaving_seat && !seat.socket.closed? }
      return nil unless next_seat
      @room.host_player_id = next_seat.player_id
      @room.host_tenure += 1
      @room.list_of_seats.each { |seat| seat.connection_path = ConnectionPath::RelayOnly }
      next_seat
    end
  end
end

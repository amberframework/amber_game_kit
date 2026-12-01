module AmberGameKit::Relay
  # When the host's phone leaves, the next seated phone (in join order) that
  # was seated while a host was connected takes the host role with the
  # latest world the relay kept, so play goes on. A phone that sat down
  # while nobody hosted never gets the role this way, the same rule a
  # hostless room applies at join. Every direct link ran to the old host, so
  # each phone goes back to the relay until its link to the new host reports
  # in.
  #
  # Returns the new host's seat, or nil when *leaving_seat* did not host or
  # no live seat taken under a host is left (the room then waits, hostless,
  # for its grace period). The registry hands the new host its reopen token
  # and tells the room.
  class HandHostRoleToNextScreen
    def initialize(@room : Room, @leaving_seat : Seat)
    end

    def perform : Seat?
      next_seat = find_next_seat
      return nil unless next_seat
      @room.host_player_id = next_seat.player_id
      @room.host_tenure += 1
      @room.list_of_seats.each { |seat| seat.connection_path = ConnectionPath::RelayOnly }
      next_seat
    end

    # True when `perform` would hand the role on now; changes nothing. The
    # registry asks before it holds the role for a departed host.
    def has_a_next_screen? : Bool
      !find_next_seat.nil?
    end

    private def find_next_seat : Seat?
      return nil unless @room.host_player_id == @leaving_seat.player_id
      list_of_eligible_player_ids = @room.list_of_player_ids_seated_under_a_host
      @room.list_of_seats.find do |seat|
        seat != @leaving_seat && !seat.socket.closed? && list_of_eligible_player_ids.includes?(seat.player_id)
      end
    end
  end
end

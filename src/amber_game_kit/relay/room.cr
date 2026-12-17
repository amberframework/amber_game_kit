module AmberGameKit::Relay
  # One shared game in relay memory: its code, the world it was opened with,
  # who is seated (in join order), who hosts, which screens watch, and the
  # latest world the host sent with its order. Nothing about a room is
  # written to disk; once every phone has been gone for the room grace
  # period the registry lets it go.
  class Room
    getter code : String
    # The world the room was opened with; reopen and seat tokens are bound to it and to the code.
    getter world_identifier : String
    # The network that opened the room, for `VisitorLimits`.
    getter opened_by_network_key : String
    property host_player_id : String = ""
    # Counts host terms; each new host gets a higher number.
    property host_tenure : Int64 = 0
    # The latest world the host sent, as the inside of its JSON string
    # (still escaped), in one buffer the room reuses for every world.
    @latest_world_json = IO::Memory.new
    # The host's `world_order` for `latest_world`.
    property latest_world_order : Int64 = 0
    # When the last phone left; nil while anyone is seated.
    property emptied_at : Time::Instant? = nil
    # When the current host was last handed a reopen token.
    property reopen_token_issued_at : Time::Instant

    # The latest world the host sent ("" before the first). Each call builds
    # a new String from the kept JSON, so it belongs on the welcome, hand-off
    # and resync paths, never on a per-message one.
    def latest_world : String
      return "" if @latest_world_json.size.zero?
      quoted = String.build(@latest_world_json.size + 2) do |text|
        text << '"'
        text.write(@latest_world_json.to_slice)
        text << '"'
      end
      String.from_json(quoted)
    end

    def latest_world=(world : String) : String
      json = world.to_json
      keep_latest_world_json(json.to_slice[1, json.bytesize - 2])
      world
    end

    # Keeps *escaped_world*, the inside of a JSON string, as the latest world.
    def keep_latest_world_json(escaped_world : Bytes) : Nil
      @latest_world_json.clear
      @latest_world_json.write(escaped_world)
    end

    getter list_of_seats = [] of Seat
    # Screens watching without a seat (TVs). They never count as players: not
    # in `empty?`, `list_of_player_ids` or the player cap, and never promoted.
    getter list_of_watchers = [] of Watcher
    # Every player ever seated while the room has been in memory, plus the
    # players a token-proven reopen named from its save; one of these goes
    # back only to a phone that proves its seat token.
    getter list_of_player_ids_ever_seated = Set(String).new
    # Players seated while a host was connected (the host itself included).
    # Only one of these may take the host role in a hostless room by showing
    # its seat token: a stranger seated while nobody hosted holds a valid
    # seat token too, so that token alone proves nothing.
    getter list_of_player_ids_seated_under_a_host = Set(String).new
    # The seat of a host whose socket dropped while the host role waits for
    # it (`GameLimits#host_handoff_grace_seconds`); nil otherwise.
    getter departed_host_seat : Seat? = nil
    @host_departed_at : Time::Instant? = nil
    @kind_allowance_by_name = {} of String => KindAllowance

    def initialize(@code : String, @world_identifier : String, opened_at : Time::Instant, @opened_by_network_key : String = "")
      @reopen_token_issued_at = opened_at
    end

    def seat_for(player_id : String) : Seat?
      list_of_seats.find { |seat| seat.player_id == player_id }
    end

    def watcher_for(watcher_identifier : String) : Watcher?
      list_of_watchers.find { |watcher| watcher.watcher_identifier == watcher_identifier }
    end

    def host_seat : Seat?
      seat_for(host_player_id)
    end

    def host_connected? : Bool
      !host_seat.nil?
    end

    def empty? : Bool
      list_of_seats.empty?
    end

    # True while a phone sits in the room or a TV watches it, its socket
    # open or not yet released.
    def has_a_screen? : Bool
      !list_of_seats.empty? || !list_of_watchers.empty?
    end

    # True while a seated phone or a watcher still has an open socket; such a
    # room is an active game under `GameLimits#max_active_games`. A room with
    # none costs the budget nothing, so whoever comes back to it is admitted
    # like a new game.
    def has_a_live_socket? : Bool
      list_of_seats.any? { |seat| !seat.socket.closed? } || list_of_watchers.any? { |watcher| !watcher.socket.closed? }
    end

    # True while a seated phone or a watcher other than *socket* still has an
    # open socket.
    def has_a_live_socket_other_than?(socket : HTTP::WebSocket) : Bool
      list_of_seats.any? { |seat| seat.socket != socket && !seat.socket.closed? } ||
        list_of_watchers.any? { |watcher| watcher.socket != socket && !watcher.socket.closed? }
    end

    def list_of_player_ids : Array(String)
      list_of_seats.map(&.player_id)
    end

    def add_seat(seat : Seat, is_seated_under_a_host : Bool = false) : Nil
      list_of_seats << seat
      list_of_player_ids_ever_seated << seat.player_id
      list_of_player_ids_seated_under_a_host << seat.player_id if is_seated_under_a_host
      @emptied_at = nil
    end

    # Remembers *player_id* as seated here under a host without seating it:
    # a reopen after a restart names the players its save holds, so each one
    # goes back only to the phone that shows its seat token.
    def remember_player_seated_under_a_host(player_id : String) : Nil
      list_of_player_ids_ever_seated << player_id
      list_of_player_ids_seated_under_a_host << player_id
    end

    def remove_seat(seat : Seat, now : Time::Instant) : Nil
      list_of_seats.delete(seat)
      @emptied_at = now if list_of_seats.empty?
    end

    # Sends every seated phone and watcher back to the relay: their direct
    # links ran to a host that is gone, and each one's link to the new host
    # reports in through `rtc_status` once it opens.
    def feed_every_screen_through_the_relay : Nil
      list_of_seats.each { |seat| seat.connection_path = ConnectionPath::RelayOnly }
      list_of_watchers.each { |watcher| watcher.connection_path = ConnectionPath::RelayOnly }
    end

    # Keeps the host role for the player of *departed_seat*, whose socket
    # dropped at *now*: `host_player_id` stays its id while nobody holds the
    # host seat.
    def hold_host_role(departed_seat : Seat, now : Time::Instant) : Nil
      @departed_host_seat = departed_seat
      @host_departed_at = now
    end

    # True while the host role waits for a departed host.
    def host_role_held? : Bool
      !@departed_host_seat.nil?
    end

    # True when the host role has waited at least *grace* for its departed host.
    def host_role_held_past?(grace : Time::Span, now : Time::Instant) : Bool
      host_departed_at = @host_departed_at
      !host_departed_at.nil? && now - host_departed_at >= grace
    end

    # Stops holding the host role: its player came back, or the wait ran out.
    def release_held_host_role : Nil
      @departed_host_seat = nil
      @host_departed_at = nil
    end

    # True when every phone has been gone for at least *grace_period*.
    def past_grace_period?(grace_period : Time::Span, now : Time::Instant) : Bool
      emptied_at = @emptied_at
      !emptied_at.nil? && empty? && now - emptied_at >= grace_period
    end

    # The room's shared allowance for a `AllowanceScope::PerRoom` kind.
    def kind_allowance(kind : MessageKind, now : Time::Instant) : KindAllowance
      @kind_allowance_by_name[kind.name] ||= KindAllowance.new(kind, now)
    end

    # How long until the room's allowance for a per-room *kind* is full
    # again at *now*; 0 when the room has sent none of that kind.
    def milliseconds_until_kind_allowance_full(kind : MessageKind, now : Time::Instant) : UInt32
      allowance = @kind_allowance_by_name[kind.name]?
      allowance ? allowance.milliseconds_until_full(now) : 0_u32
    end
  end
end

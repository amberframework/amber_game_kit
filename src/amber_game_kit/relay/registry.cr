module AmberGameKit::Relay
  # Keeps every open room in memory and routes messages between phones.
  #
  # The first phone in a room hosts it: it runs the game rules and sends the
  # world out. When the host's phone leaves, the role waits for it through
  # the host handoff grace (a reload comes back as host); then the next
  # seated phone takes the host role (`HandHostRoleToNextScreen`) with the
  # latest world the relay kept, and gets the reopen token; guests never
  # hold one. A room whose phones have all gone stays in memory for the room
  # grace period, then is let go; nothing is written to disk.
  #
  # The relay forwards only the kinds in the game's frozen `MessageKindSet`:
  # a kind from the wrong role, over its size, or past its allowance is
  # dropped. Direct links: the host and one other phone trade
  # `direct_link_signal` messages through the relay; a phone that reports a
  # working data channel in `rtc_status` stops getting the
  # `Delivery::ToEveryoneElseTheRelayFeeds` kinds (`snapshot`, `position`)
  # from the relay, since the host feeds it.
  #
  # Watchers: a screen that sends `watch` with a room code (a TV) gets a
  # relay-made id (`WATCHER_ID_PREFIX`), the latest world, and the kinds
  # whose `MessageKind#watcher_delivery` is `LikeGuests`, as a guest would.
  # It holds no seat, may send only `direct_link_signal` to the host,
  # `rtc_status` and `rtc_open_time`, and the host hears `watcher_joined`
  # and `watcher_left`. At most `GameLimits#max_watchers_per_room` watch.
  class Registry
    Log = ::Log.for(self)

    CODE_LETTERS = "BCDFGHJKLMNPQRSTVWXZ"
    CODE_LENGTH  = 4
    # Ids a phone may give itself; short and plain.
    SCREEN_ID_PATTERN = /\A[a-z0-9-]{1,32}\z/
    # World ids come from the phone too.
    WORLD_IDENTIFIER_PATTERN = /\A[A-Za-z0-9_-]{1,64}\z/
    # Every watcher id starts with this; a player id never may.
    WATCHER_ID_PREFIX = "tv-"
    # Random bytes after `WATCHER_ID_PREFIX` (twice as many hex digits).
    WATCHER_ID_RANDOM_BYTES = 6
    # The one game kind a watcher may send, and only to the host.
    DIRECT_LINK_SIGNAL_KIND = "direct_link_signal"
    # Replies that turn a phone away (in `body`).
    EVERY_TABLE_FULL           = "every_table_full"
    EVERY_SCREEN_TAKEN         = "every_screen_taken"
    TOO_MANY_ROOMS_FROM_HERE   = "too_many_rooms_from_this_network"
    TOO_MANY_WRONG_CODES       = "too_many_wrong_codes"
    TRY_AGAIN_IN_A_FEW_MINUTES = "try_again_in_a_few_minutes"
    SEAT_TAKEN                 = "seat_taken"
    BAD_PLAYER_ID              = "bad_player_id"
    BAD_WORLD_IDENTIFIER       = "bad_world_identifier"
    WORLD_TOO_LARGE            = "world_too_large"
    HOUSEKEEPING_EVERY         = 30.seconds
    # How often housekeeping looks for a held host role whose grace ran out,
    # so a handoff lands at most this long after `host_handoff_grace_seconds`.
    HOST_HANDOFF_SWEEP_EVERY = 1.second
    # The close code a socket gets after `seat_moved`: the same player sat
    # down on a newer socket (another tab or window of the same phone).
    SEAT_MOVED_CLOSE_CODE = 4001
    # The most player ids a reopening `open` may name for the room to remember.
    MAX_REMEMBERED_PLAYER_IDS = 64
    # The shortest `server.secret_key_base` the relay boots with; seat and
    # reopen tokens are keyed from it.
    MIN_SECRET_KEY_BASE_BYTES   =   32
    BUDGET_TOLERANCE            = 1e-9
    MIN_TURN_CREDENTIAL_RENEWAL = 1.second
    # Each guest's allowance for `rtc_status`: a guest flipping between a
    # data channel and the relay would otherwise make the relay resend the
    # whole world on every flip.
    RTC_STATUS_ALLOWANCE_KIND = MessageKind.new("rtc_status", 64, SenderRole::Guest, Delivery::ToHost, 2.0, 4)

    getter message_kind_set : MessageKindSet
    getter game_limits : GameLimits
    getter webrtc_settings : WebrtcSettings
    getter game_cost : GameCost
    getter client_address_rules : ClientAddressRules
    getter list_of_cloudflare_address_ranges : Array(AddressRange)
    getter reopen_token : ReopenToken
    getter seat_token : SeatToken
    # The port of the TLS listener once it is bound; 0 while it is off.
    property tls_listener_port : Int32 = 0
    @visitor_limits : VisitorLimits
    @room_by_code = {} of String => Room
    @seat_by_socket = {} of UInt64 => {Room, Seat}
    @watcher_by_socket = {} of UInt64 => {Room, Watcher}
    @network_key_by_socket = {} of UInt64 => String
    @message_allowance_by_socket = {} of UInt64 => MessageAllowance
    @listener_route_by_socket = {} of UInt64 => ListenerRoute
    @open_time_histogram = OpenTimeHistogram.new
    @lock = Mutex.new
    @is_housekeeping_running = false
    # One buffer for every game message passed on from its frame.
    @outgoing_game_message = OutgoingGameMessage.new

    def initialize(@message_kind_set : MessageKindSet, @game_limits : GameLimits = GameLimits.new,
                   @webrtc_settings : WebrtcSettings = WebrtcSettings.new, @game_cost : GameCost = GameCost.new,
                   secret_key_base : String = "", @client_address_rules : ClientAddressRules = ClientAddressRules.new)
      if secret_key_base.bytesize < MIN_SECRET_KEY_BASE_BYTES
        raise SettingsRefused.new("server.secret_key_base must be at least #{MIN_SECRET_KEY_BASE_BYTES} bytes: seat and reopen tokens are keyed from it")
      end
      @game_cost.check_figures!
      @reopen_token = ReopenToken.new(secret_key_base)
      @seat_token = SeatToken.new(secret_key_base)
      @visitor_limits = VisitorLimits.new(@game_limits, @client_address_rules.ipv6_prefix_length)
      @list_of_cloudflare_address_ranges = @client_address_rules.list_of_cloudflare_address_ranges
    end

    # The registry a game's relay runs, from the settings the game registered
    # (`AmberGameKit::Relay.register_settings`) and its message kinds. Raises
    # `SettingsRefused` when no `server.secret_key_base` is configured, or
    # when Amber's WebSocket message limit cannot carry a `party_copy`.
    def self.from_amber_settings(list_of_game_kinds : Array(MessageKind) = [] of MessageKind) : self
      settings = Amber.settings
      # With no configured secret, Amber answers a random one for this
      # process; tokens keyed from it would not outlive a restart.
      unless settings.has_a_configured_secret_key_base?
        raise SettingsRefused.new("server.secret_key_base is not set: seat and reopen tokens are keyed from it and must outlive a restart")
      end
      game_limits = settings.custom(:game_limits, GameLimits)
      message_kind_set = MessageKindSet.for_game(game_limits, list_of_game_kinds)
      max_websocket_message_bytes = settings.params.max_websocket_message_bytes
      message_kind_set.check_websocket_limit!(max_websocket_message_bytes)
      needed = message_kind_set.smallest_websocket_message_bytes
      if max_websocket_message_bytes > 2 * needed
        Log.warn { "params.max_websocket_message_bytes is #{max_websocket_message_bytes}; the game's messages need #{needed}, so set it near that" }
      end

      new(message_kind_set, game_limits, settings.custom(:webrtc, WebrtcSettings), settings.custom(:game_cost, GameCost),
        settings.secret_key_base, settings.custom(:client_address, ClientAddressRules))
    end

    # The listener a connection that arrived at *local_address* came in on.
    def listener_route_for(local_address : Socket::Address?) : ListenerRoute
      ListenerRoute.for_local_address(local_address, tls_listener_port)
    end

    # Records which listener an admitted *socket* came in on, before its first
    # message; `#release` forgets it.
    def note_listener_route(socket : HTTP::WebSocket, route : ListenerRoute) : Nil
      @lock.synchronize { @listener_route_by_socket[socket.object_id] = route }
    end

    # Notes a new connection's visitor address. False (and the socket is
    # closed) when its network already holds its share of connections.
    def admit_connection(socket : HTTP::WebSocket, client_address : String) : Bool
      @lock.synchronize do
        network_key = @visitor_limits.network_key_for(client_address)
        unless @visitor_limits.admit_connection?(network_key)
          Log.warn { "turned a connection away: #{network_key} holds #{@game_limits.max_connections_per_network}" }
          return false
        end
        @network_key_by_socket[socket.object_id] = network_key
        true
      end
    end

    # Spends one message from the socket's allowance over every kind.
    def judge_message_rate(socket : HTTP::WebSocket, now : Time::Instant = Time.instant) : MessageVerdict
      @lock.synchronize do
        allowance = @message_allowance_by_socket[socket.object_id] ||= MessageAllowance.new(@game_limits, now)
        allowance.judge_message(now)
      end
    end

    def handle(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant = Time.instant, now_utc : Time = Time.utc) : Nil
      @lock.synchronize do
        # These names are `MessageKindSet::LIST_OF_CONTROL_KIND_NAMES`; keep
        # the two in step.
        case envelope.kind
        when "open"          then open_room(envelope, socket, now, now_utc)
        when "join"          then join_room(envelope, socket, now, now_utc)
        when "watch"         then watch_room(envelope, socket, now, now_utc)
        when "rtc_status"    then record_connection_path(envelope, socket, now)
        when "rtc_open_time" then record_open_time(envelope, socket)
        else                      forward_message(envelope, socket, now, now_utc)
        end
      end
    end

    # Passes on a game message straight from its frame's bytes (see
    # `GameMessageFrame`), with the checks `#handle` makes, and returns true;
    # the envelope goes to every recipient as the same bytes and nothing is
    # allocated for it. Returns false, having done nothing, for a frame
    # `#handle` must read as an `Envelope`: one outside the narrow form, a
    # control kind, `direct_link_signal`, a kind delivered to an addressee, or
    # a message from a watcher.
    def pass_on_game_message_frame(payload : Bytes, socket : HTTP::WebSocket, now : Time::Instant = Time.instant) : Bool
      frame = GameMessageFrame.parse?(payload)
      return false unless frame
      @lock.synchronize do
        kind = @message_kind_set.kind_named?(frame.kind)
        return false unless kind
        return false if kind.name == DIRECT_LINK_SIGNAL_KIND || kind.delivery.to_addressee?
        return false if @watcher_by_socket.has_key?(socket.object_id)
        seated = @seat_by_socket[socket.object_id]?
        return true unless seated
        room, sender = seated
        is_hosting = room.host_player_id == sender.player_id
        return true unless admits_game_message?(room, sender, kind, frame.body_bytesize, is_hosting, now)
        world_order = 0_i64
        if kind.name == "snapshot"
          room.keep_latest_world_json(frame.escaped_body)
          room.latest_world_order = frame.world_order
          world_order = frame.world_order
        end
        outgoing = @outgoing_game_message.write(kind.name, room.code, sender.player_id, frame, world_order)
        deliver(room, sender, kind, "", outgoing, is_hosting)
      end
      true
    end

    # Frees this socket's seat or watch, if it has one. A host's room keeps the host
    # role for it through `GameLimits#host_handoff_grace_seconds` while
    # another phone is seated (`hand_host_roles_past_handoff_grace` hands it on
    # after), or gets a new host at once when that grace is 0.
    def release(socket : HTTP::WebSocket, now : Time::Instant = Time.instant, now_utc : Time = Time.utc) : Nil
      @lock.synchronize do
        key = socket.object_id
        @message_allowance_by_socket.delete(key)
        @listener_route_by_socket.delete(key)
        if network_key = @network_key_by_socket.delete(key)
          @visitor_limits.release_connection(network_key)
        end
        stop_watching(socket)
        unseat(socket, now, now_utc)
      end
    end

    # Lets go of every room whose phones have all been gone for the room
    # grace period.
    def drop_rooms_past_grace_period(now : Time::Instant = Time.instant) : Nil
      @lock.synchronize { drop_idle_rooms(now) }
    end

    # Hands the host role on in every room whose departed host has been gone
    # for `GameLimits#host_handoff_grace_seconds`. The room hears `peer_left`
    # for that host and `host_changed` now, the same messages, once each, that
    # a grace of 0 sends the moment the socket drops.
    def hand_host_roles_past_handoff_grace(now : Time::Instant = Time.instant, now_utc : Time = Time.utc) : Nil
      @lock.synchronize do
        grace = @game_limits.host_handoff_grace
        @room_by_code.each_value do |room|
          departed_host_seat = room.departed_host_seat
          next unless departed_host_seat && room.host_role_held_past?(grace, now)
          room.release_held_host_role
          Log.info { "room #{room.code} handed its host role on after the host handoff grace" }
          announce_departure(room, departed_host_seat, now, now_utc)
        end
      end
    end

    # Hands each connected host a fresh reopen token once its last one is
    # `GameLimits#reopen_token_reissue_minutes` old.
    def reissue_reopen_tokens(now : Time::Instant = Time.instant, now_utc : Time = Time.utc) : Nil
      @lock.synchronize do
        @room_by_code.each_value do |room|
          host_seat = room.host_seat
          next unless host_seat && now - room.reopen_token_issued_at >= @game_limits.reopen_token_reissue_interval
          send_to(host_seat.socket, Envelope.new("reopen_token", room.code, host_seat.player_id,
            world_identifier: room.world_identifier, reopen_token: issue_reopen_token(room, now, now_utc)))
          Log.info { "reissued the reopen token of room #{room.code} to its host" }
        end
      end
    end

    # Hands on held host roles every `HOST_HANDOFF_SWEEP_EVERY`, and runs the
    # grace-period drop, the reopen token reissue and the visitor limits'
    # sweep every `HOUSEKEEPING_EVERY`, for the life of the process.
    def start_housekeeping : Nil
      return if @is_housekeeping_running
      @is_housekeeping_running = true
      spawn(name: "relay housekeeping") do
        last_housekeeping_at = Time.instant
        loop do
          sleep HOST_HANDOFF_SWEEP_EVERY
          begin
            now = Time.instant
            hand_host_roles_past_handoff_grace(now)
            next if now - last_housekeeping_at < HOUSEKEEPING_EVERY
            last_housekeeping_at = now
            drop_rooms_past_grace_period(now)
            reissue_reopen_tokens(now)
            @lock.synchronize { @visitor_limits.forget_quiet_networks(now) }
          rescue ex
            Log.error(exception: ex) { "relay housekeeping failed" }
          end
        end
      end
    end

    def room_count : Int32
      @lock.synchronize { @room_by_code.size }
    end

    def has_room?(code : String) : Bool
      @lock.synchronize { @room_by_code.has_key?(code.upcase) }
    end

    # Rooms with at least one phone or TV connected.
    def active_game_count : Int32
      @lock.synchronize { count_active_games }
    end

    # Guests and watchers by how they reach their host. Hosts are not
    # counted: each one is the far end of its room's links.
    def screen_count_by_connection_path : Hash(ConnectionPath, Int32)
      @lock.synchronize do
        count_by_path = ConnectionPath.values.to_h { |path| {path, 0} }
        each_guest_screen { |screen| count_by_path[screen.connection_path] += 1 }
        count_by_path
      end
    end

    # Every seated phone and watcher with an open socket, hosts included, by
    # the listener it came in on.
    def screen_count_by_listener_route : Hash(ListenerRoute, Int32)
      @lock.synchronize do
        count_by_route = ListenerRoute.values.to_h { |route| {route, 0} }
        @room_by_code.each_value do |room|
          list_of_routes_in(room).each { |route| count_by_route[route] += 1 }
        end
        count_by_route
      end
    end

    # The share of the CPU budget the running games use, 1.0 being all of it.
    def game_cost_budget_used : Float64
      @lock.synchronize { sum_game_costs }
    end

    # The share of guests and watchers on the relay WebSocket only, over
    # every room (1.0 while there are none).
    def relay_only_screen_share : Float64
      @lock.synchronize do
        screen_count = 0
        relay_only_count = 0
        each_guest_screen do |screen|
          screen_count += 1
          relay_only_count += 1 if screen.relay_feeds?
        end
        screen_count.zero? ? 1.0 : relay_only_count / screen_count
      end
    end

    # The health line's time-to-open figures per path.
    def open_time_text : String
      @lock.synchronize { @open_time_histogram.text }
    end

    # Opens a room as host. With a code and a reopen token that verifies for
    # that code and the phone's world: the room reopens under the same code
    # when it is not in memory, and the phone joins it when it is open with
    # the same world. Anything else opens a new room under a fresh code.
    private def open_room(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      drop_idle_rooms(now)
      player_id = envelope.player_id
      world_identifier = envelope.world_identifier
      return refuse(socket, "", BAD_PLAYER_ID) unless player_id_acceptable?(player_id)
      return refuse(socket, "", BAD_WORLD_IDENTIFIER) unless WORLD_IDENTIFIER_PATTERN.matches?(world_identifier)
      return refuse(socket, "", WORLD_TOO_LARGE) if envelope.body.bytesize > @game_limits.max_world_bytes
      requested = envelope.code.upcase
      is_reopening = valid_code?(requested) && @reopen_token.valid?(envelope.reopen_token, requested, world_identifier, now_utc)
      if is_reopening
        if open_room = @room_by_code[requested]?
          if open_room.world_identifier == world_identifier
            take_a_seat(open_room, envelope, socket, now, now_utc)
            return
          end
          # The code is open with a different world: this world gets a fresh code.
          is_reopening = false
        end
      end
      network_key = network_key_of(socket)
      unless @visitor_limits.may_open_a_room?(network_key, now)
        send_to(socket, Envelope.new("full", body: TOO_MANY_ROOMS_FROM_HERE))
        Log.warn { "turned a room away: #{network_key} opened #{@game_limits.max_new_rooms_per_network_per_hour} this hour" }
        return
      end
      unless admits_another_game?(socket) && @room_by_code.size < @game_limits.max_rooms_in_memory
        send_to(socket, Envelope.new("full", body: EVERY_TABLE_FULL))
        return
      end
      code = is_reopening ? requested : fresh_code
      room = Room.new(code, world_identifier, now, network_key)
      room.latest_world = envelope.body
      room.latest_world_order = envelope.world_order
      remember_players_of_the_save(room, envelope.list_of_player_ids) if is_reopening
      @room_by_code[code] = room
      @visitor_limits.note_room_opened(network_key, now)
      seat(room, player_id, socket, envelope, now, now_utc)
      Log.info { "room #{code} #{is_reopening ? "reopened" : "opened"} (#{@room_by_code.size} in memory)" }
    end

    private def join_room(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      code = envelope.code.upcase
      if room = @room_by_code[code]?
        take_a_seat(room, envelope, socket, now, now_utc)
        return
      end
      answer_missing_room(socket, code, now)
    end

    # Answers a `join` or `watch` that named *code*, which has no room:
    # `no_room`, counted as one wrong code for the sender's network, or
    # `full` once that network or the whole relay has named too many.
    private def answer_missing_room(socket : HTTP::WebSocket, code : String, now : Time::Instant) : Nil
      network_key = network_key_of(socket)
      unless @visitor_limits.may_try_a_join_code?(network_key, code, now)
        send_to(socket, Envelope.new("full", body: TOO_MANY_WRONG_CODES))
        Log.warn { "turned a join or watch away: #{network_key} named #{@game_limits.max_wrong_join_codes_per_network_per_hour} wrong codes this hour" }
        return
      end
      unless @visitor_limits.relay_wide_miss_allowed?(network_key, code, now)
        send_to(socket, Envelope.new("full", body: TRY_AGAIN_IN_A_FEW_MINUTES))
        Log.warn { "turned a join or watch away: the relay heard #{@game_limits.max_wrong_join_codes_per_hour} wrong codes this hour" }
        return
      end
      @visitor_limits.note_wrong_join_code(network_key, code, now)
      send_to(socket, Envelope.new("no_room", code))
    end

    # Seats the player *envelope* names in *room*, or tells the phone why not.
    # A player once seated in this room goes back only to a phone that shows
    # the seat token this room issued it (a token is bound to the code, so one
    # minted in another room proves nothing). A room with no connected host
    # gives the host role only to a phone that proves it belongs there: a
    # reopen token for this code and world, or this room's seat token for a
    # player once seated here while a host was connected. Anyone else,
    # including a stranger rejoining with the seat token its own hostless
    # welcome gave it, waits as a guest, without the world or a reopen token,
    # until a host arrives.
    private def take_a_seat(room : Room, envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      player_id = envelope.player_id
      return refuse(socket, room.code, BAD_PLAYER_ID) unless player_id_acceptable?(player_id)
      is_seat_proven = @seat_token.valid?(envelope.seat_token, room.code, room.world_identifier, player_id, now_utc)
      if @seat_token.enabled? && !is_seat_proven && room.list_of_player_ids_ever_seated.includes?(player_id)
        Log.info { "refused a join that named a seat in #{room.code} without its token" }
        return refuse(socket, room.code, SEAT_TAKEN)
      end
      if room.list_of_seats.size >= @game_limits.max_players_per_room && room.seat_for(player_id).nil?
        send_to(socket, Envelope.new("full", room.code))
        return
      end
      # A room with no live socket costs nothing, so coming back to it starts
      # a game again at the new-game price.
      unless room.has_a_live_socket? || admits_another_game?(socket)
        send_to(socket, Envelope.new("full", room.code, body: EVERY_TABLE_FULL))
        return
      end
      holds_reopen_token = @reopen_token.valid?(envelope.reopen_token, room.code, room.world_identifier, now_utc)
      may_take_host_role = holds_reopen_token || (is_seat_proven && room.list_of_player_ids_seated_under_a_host.includes?(player_id))
      seat(room, player_id, socket, envelope, now, now_utc, is_seat_proven, may_take_host_role)
    end

    private def seat(room : Room, player_id : String, socket : HTTP::WebSocket, envelope : Envelope, now : Time::Instant,
                     now_utc : Time, is_seat_proven : Bool = false, may_take_host_role : Bool = true) : Nil
      # A socket is one screen: sitting down ends its watch, and taking
      # another seat first frees this one.
      stop_watching(socket)
      if seated = @seat_by_socket[socket.object_id]?
        unseat(socket, now, now_utc) unless seated[0] == room && seated[1].player_id == player_id
      end
      # The same player on a new socket replaces its old one, and the old
      # socket hears why before it is closed, so that page stops instead of
      # sitting in a room that no longer sends it anything.
      if previous = room.seat_for(player_id)
        @seat_by_socket.delete(previous.socket.object_id)
        room.list_of_seats.delete(previous)
        tell_replaced_socket(previous.socket, room, player_id) unless previous.socket == socket
      end
      was_host_connected = room.host_connected?
      # While the role is held for a departed host, only that host's player
      # takes it, and with the proof a hostless room asks for; anyone else
      # sits down as a guest of the host that is coming back.
      was_host_role_held = room.host_role_held?
      has_a_host = was_host_connected || was_host_role_held
      is_hosting = if was_host_connected
                     room.host_player_id == player_id
                   elsif was_host_role_held
                     room.host_player_id == player_id && may_take_host_role
                   else
                     may_take_host_role
                   end
      new_seat = Seat.new(player_id, socket, now, is_seat_proven)
      room.add_seat(new_seat, is_seated_under_a_host: has_a_host || is_hosting)
      @seat_by_socket[socket.object_id] = {room, new_seat}
      reopen_token_text = ""
      if is_hosting
        is_new_host = room.host_player_id != player_id
        room.host_player_id = player_id
        room.host_tenure += 1
        reopen_token_text = issue_reopen_token(room, now, now_utc)
        # A host back inside its handoff grace is no news to the room: the
        # others never heard it leave, so they hear no host_changed now.
        room.release_held_host_role
        # A host sitting down is always one arriving where none was
        # connected: a new host, one back for its held role, or one whose
        # page reloaded (its old seat was removed above, before
        # `was_host_connected` was read), so `was_host_connected` is false
        # here. It has no direct link yet: every link ran to a page that is
        # gone, so each phone and watcher goes back to the relay until its
        # link to this host reports in.
        room.feed_every_screen_through_the_relay
        if is_new_host
          send_to_others(room, player_id, Envelope.new("host_changed", room.code, player_id, host_player_id: player_id))
        end
      end
      # A guest waiting in a hostless room gets the world from the host that
      # arrives, not from the relay.
      is_sent_the_world = is_hosting || has_a_host
      welcome_world = is_sent_the_world ? room.latest_world : ""
      send_to(socket, Envelope.new("welcome", room.code, player_id, role: is_hosting ? "host" : "guest", body: welcome_world,
        list_of_player_ids: room.list_of_player_ids, webrtc: introduction_for(room), host_player_id: room.host_player_id,
        host_tenure: room.host_tenure, world_identifier: room.world_identifier, reopen_token: reopen_token_text,
        seat_token: @seat_token.issue(room.code, room.world_identifier, player_id, now_utc + @game_limits.seat_token_lifetime),
        seat_proven: is_seat_proven, world_order: is_sent_the_world ? room.latest_world_order : 0_i64,
        party_copy_refill_ms: is_hosting ? room.milliseconds_until_kind_allowance_full(@message_kind_set["party_copy"], now) : 0_u32))
      if is_hosting
        introduce_everyone_to_host(room)
      else
        announce_arrival(room, new_seat)
        renew_credentials_past_half_life(room.host_seat, room, now)
      end
    end

    # Sends `seat_moved` to a socket whose seat its player took on another
    # socket, then closes it with `SEAT_MOVED_CLOSE_CODE`.
    private def tell_replaced_socket(socket : HTTP::WebSocket, room : Room, player_id : String) : Nil
      return if socket.closed?
      send_to(socket, Envelope.new("seat_moved", room.code, player_id))
      socket.close(HTTP::WebSocket::CloseCode.new(SEAT_MOVED_CLOSE_CODE), "seat moved to another socket")
      Log.info { "moved a seat in #{room.code} to a newer socket of the same player" }
    rescue ex : IO::Error
      Log.debug { "the replaced socket in #{room.code} was already gone: #{ex.message}" }
    end

    # A token-proven reopen names the players its save holds; each goes back
    # only to a phone that shows its seat token, as if the room had never
    # left memory. Ids of the wrong shape are skipped, and at most
    # `MAX_REMEMBERED_PLAYER_IDS` are kept.
    private def remember_players_of_the_save(room : Room, list_of_player_ids : Array(String)) : Nil
      list_of_player_ids.select { |player_id| player_id_acceptable?(player_id) }.first(MAX_REMEMBERED_PLAYER_IDS).each do |player_id|
        room.remember_player_seated_under_a_host(player_id)
      end
    end

    # Frees *socket*'s seat. A departing host whose role another seated phone
    # could take keeps it through the host handoff grace, and the room hears
    # nothing yet: guests learn of the handoff once, when it happens
    # (`hand_host_roles_past_handoff_grace`), and never when the host is back
    # inside the grace. Otherwise the room hears `peer_left` now, and a
    # host's room gets its new host.
    private def unseat(socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      seated = @seat_by_socket.delete(socket.object_id)
      return unless seated
      room, leaving_seat = seated
      return unless room.list_of_seats.includes?(leaving_seat)
      room.remove_seat(leaving_seat, now)
      if @game_limits.host_handoff_grace_seconds > 0 && HandHostRoleToNextScreen.new(room, leaving_seat).has_a_next_screen?
        room.hold_host_role(leaving_seat, now)
        Log.info { "room #{room.code} holds its host role for #{@game_limits.host_handoff_grace_seconds} s while its host is away" }
        return
      end
      announce_departure(room, leaving_seat, now, now_utc)
    end

    # Tells the room *leaving_seat* left and, when it hosted, hands the host
    # role to the next seated phone.
    private def announce_departure(room : Room, leaving_seat : Seat, now : Time::Instant, now_utc : Time) : Nil
      send_to_room(room, Envelope.new("peer_left", room.code, leaving_seat.player_id, list_of_player_ids: room.list_of_player_ids))
      new_host_seat = HandHostRoleToNextScreen.new(room, leaving_seat).perform
      tell_room_about_new_host(room, new_host_seat, now, now_utc) if new_host_seat
    end

    # The new host gets the role, the latest world and a fresh reopen token;
    # everyone else hears who hosts now.
    private def tell_room_about_new_host(room : Room, new_host_seat : Seat, now : Time::Instant, now_utc : Time) : Nil
      new_host_seat.credentials_minted_at = now
      send_to(new_host_seat.socket, Envelope.new("role", room.code, new_host_seat.player_id, role: "host", body: room.latest_world,
        list_of_player_ids: room.list_of_player_ids, webrtc: introduction_for(room), host_player_id: new_host_seat.player_id,
        host_tenure: room.host_tenure, world_identifier: room.world_identifier, reopen_token: issue_reopen_token(room, now, now_utc),
        world_order: room.latest_world_order))
      # Watchers' links ran to the old host too (`HandHostRoleToNextScreen`
      # already sent every seated phone back to the relay).
      room.feed_every_screen_through_the_relay
      send_to_others(room, new_host_seat.player_id, Envelope.new("host_changed", room.code, new_host_seat.player_id,
        host_player_id: new_host_seat.player_id))
      introduce_everyone_to_host(room)
    end

    private def issue_reopen_token(room : Room, now : Time::Instant, now_utc : Time) : String
      room.reopen_token_issued_at = now
      @reopen_token.issue(room.code, room.world_identifier, now_utc + @game_limits.reopen_token_lifetime)
    end

    # Forwards one game message under the kind's rules; drops it (silently,
    # logged at debug) when the kind is not registered, the sender holds the
    # wrong role, the body is over the kind's size, or the allowance is spent.
    private def forward_message(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      kind = @message_kind_set[envelope.kind]?
      return unless kind
      if watching = @watcher_by_socket[socket.object_id]?
        forward_watcher_signal(envelope, kind, watching[0], watching[1], now)
        return
      end
      seated = @seat_by_socket[socket.object_id]?
      return unless seated
      room, sender = seated
      is_hosting = room.host_player_id == sender.player_id
      return unless admits_game_message?(room, sender, kind, envelope.body.bytesize, is_hosting, now)
      if kind.name == DIRECT_LINK_SIGNAL_KIND
        direct_link_signal = DirectLinkSignal.from_body?(envelope.body)
        return unless direct_link_signal
        renew_link_credentials(room, sender, envelope.to_player_id, now) if is_hosting && direct_link_signal.offer?
      end
      world_order = 0_i64
      if kind.name == "snapshot"
        room.latest_world = envelope.body
        room.latest_world_order = envelope.world_order
        world_order = envelope.world_order
      end
      outgoing = Envelope.new(kind.name, room.code, sender.player_id, to_player_id: envelope.to_player_id, body: envelope.body,
        world_order: world_order).to_json
      deliver(room, sender, kind, envelope.to_player_id, outgoing.to_slice, is_hosting)
    end

    # Whether a game message of *kind* from *sender* may go on: the sender
    # holds the kind's role, the body is within the kind's size, and the
    # allowance has a message left (which this spends). Each refusal is
    # logged at debug.
    private def admits_game_message?(room : Room, sender : Seat, kind : MessageKind, body_bytesize : Int32, is_hosting : Bool,
                                     now : Time::Instant) : Bool
      unless kind.sender_role.allows?(is_hosting)
        Log.debug { "dropped #{kind.name} from the wrong role in #{room.code}" }
        return false
      end
      if body_bytesize > kind.max_bytes
        Log.debug { "dropped #{kind.name} over #{kind.max_bytes} bytes in #{room.code}" }
        return false
      end
      allowance = kind.allowance_scope.per_room? ? room.kind_allowance(kind, now) : sender.kind_allowance(kind, now)
      unless allowance.spend?(now)
        Log.debug { "dropped #{kind.name} past its allowance in #{room.code}" }
        return false
      end
      true
    end

    # A watcher sends one game kind only: `direct_link_signal`, addressed to
    # the host, within its own allowance. Every other kind is dropped.
    private def forward_watcher_signal(envelope : Envelope, kind : MessageKind, room : Room, watcher : Watcher, now : Time::Instant) : Nil
      unless kind.name == DIRECT_LINK_SIGNAL_KIND
        Log.debug { "dropped #{kind.name} from a watcher in #{room.code}" }
        return
      end
      host_seat = room.host_seat
      return unless host_seat && envelope.to_player_id == host_seat.player_id
      if envelope.body.bytesize > kind.max_bytes
        Log.debug { "dropped #{kind.name} over #{kind.max_bytes} bytes from a watcher in #{room.code}" }
        return
      end
      unless watcher.kind_allowance(kind, now).spend?(now)
        Log.debug { "dropped #{kind.name} past a watcher's allowance in #{room.code}" }
        return
      end
      return unless DirectLinkSignal.from_body?(envelope.body)
      send_to(host_seat.socket, Envelope.new(kind.name, room.code, watcher.watcher_identifier, to_player_id: host_seat.player_id,
        body: envelope.body))
    end

    private def deliver(room : Room, sender : Seat, kind : MessageKind, to_player_id : String, message : Bytes, is_hosting : Bool) : Nil
      case kind.delivery
      in .to_host?
        host_seat = room.host_seat
        send_text(host_seat.socket, message) if host_seat && host_seat != sender
      in .to_everyone_else?
        room.list_of_seats.each { |seat| send_text(seat.socket, message) unless seat == sender }
        deliver_to_watchers(room, kind, message, is_only_relay_fed: false)
      in .to_everyone_else_the_relay_feeds?
        room.list_of_seats.each { |seat| send_text(seat.socket, message) unless seat == sender || !seat.relay_feeds? }
        deliver_to_watchers(room, kind, message, is_only_relay_fed: true)
      in .to_addressee?
        # The host may address anyone, watchers included; any other phone only the host.
        return unless is_hosting || to_player_id == room.host_player_id
        target = room.seat_for(to_player_id)
        if target
          send_text(target.socket, message) unless target == sender
        elsif is_hosting && (watcher = room.watcher_for(to_player_id))
          send_text(watcher.socket, message)
        end
      end
    end

    # Sends a kind to everyone else on to the room's watchers when its
    # `watcher_delivery` says they get it as guests do.
    private def deliver_to_watchers(room : Room, kind : MessageKind, message : Bytes, is_only_relay_fed : Bool) : Nil
      return unless kind.watcher_delivery.like_guests?
      room.list_of_watchers.each do |watcher|
        send_text(watcher.socket, message) unless is_only_relay_fed && !watcher.relay_feeds?
      end
    end

    # A guest or watcher says how it reaches the host now. One that falls
    # back to the relay gets the latest world at once; the host hears every
    # change.
    private def record_connection_path(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant) : Nil
      found = room_and_guest_screen_for(socket)
      return unless found
      room, screen = found
      unless screen.kind_allowance(RTC_STATUS_ALLOWANCE_KIND, now).spend?(now)
        Log.debug { "dropped rtc_status past its allowance in #{room.code}" }
        return
      end

      path = ConnectionPath.from_status(envelope.body)
      return unless path
      previous_path = screen.connection_path
      screen.connection_path = path
      if previous_path.data_channel? && !path.data_channel?
        send_to(socket, Envelope.new("snapshot", room.code, room.host_player_id, body: room.latest_world,
          world_order: room.latest_world_order))
      end
      return if path == previous_path
      if host_seat = room.host_seat
        send_to(host_seat.socket, Envelope.new("screen_path", room.code, screen_identifier_of(screen), body: envelope.body))
      end
    end

    # A guest or watcher reports how long its link took to open. It counts
    # only for the path the screen last reported, so a screen cannot add
    # figures for a path it is not on.
    private def record_open_time(envelope : Envelope, socket : HTTP::WebSocket) : Nil
      found = room_and_guest_screen_for(socket)
      return unless found
      _room, screen = found
      report = OpenTimeReport.from_json(envelope.body)
      path = ConnectionPath.from_status(report.path)
      return unless path && path.data_channel? && screen.connection_path == path
      @open_time_histogram.record(path, report.ms)
    rescue JSON::ParseException | JSON::SerializableError
      Log.debug { "ignored an rtc_open_time body that was not a report" }
    end

    # The room and screen of *socket* when it is a seated guest or a watcher;
    # nil for a host or a socket with neither.
    private def room_and_guest_screen_for(socket : HTTP::WebSocket) : {Room, Seat | Watcher}?
      if seated = @seat_by_socket[socket.object_id]?
        room, seat = seated
        return nil if room.host_player_id == seat.player_id
        return {room, seat}
      end
      if watching = @watcher_by_socket[socket.object_id]?
        return watching
      end
      nil
    end

    private def screen_identifier_of(screen : Seat | Watcher) : String
      if screen.is_a?(Watcher)
        screen.watcher_identifier
      else
        screen.player_id
      end
    end

    # Answers `watch`: the screen watches the room *envelope* names as a TV,
    # under an id the relay makes. A missing room answers like a `join` to
    # one (`answer_missing_room`); a room whose watcher slots are all taken
    # by live screens answers `full` with `EVERY_SCREEN_TAKEN`; a room with
    # no live socket admits the watcher only when a new game would fit. The
    # watcher gets the latest world and its order while the room has a host
    # (connected or held for its return), and the host hears `watcher_joined`.
    #
    # A socket that already watches this room and asks again gets the same
    # welcome under the same watcher id, and the host hears nothing, so it
    # keeps its link to that screen. A socket that sits or watches elsewhere
    # keeps its seat or watch when the room turns it away, and gives it up
    # only once it is admitted here.
    private def watch_room(envelope : Envelope, socket : HTTP::WebSocket, now : Time::Instant, now_utc : Time) : Nil
      code = envelope.code.upcase
      room = @room_by_code[code]?
      unless room
        answer_missing_room(socket, code, now)
        return
      end
      if (watching = @watcher_by_socket[socket.object_id]?) && watching[0] == room
        welcome_watcher(room, watching[1])
        return
      end
      # A watcher whose socket has closed gives its slot back now, without
      # waiting for its release.
      room.list_of_watchers.select(&.socket.closed?).each { |closed_watcher| stop_watching(closed_watcher.socket) }
      if room.list_of_watchers.size >= @game_limits.max_watchers_per_room
        send_to(socket, Envelope.new("full", room.code, body: EVERY_SCREEN_TAKEN))
        return
      end
      # A TV coming back to a room nobody is in is priced like a new game. The
      # room this socket leaves is not counted when this socket is its last
      # live one, since watching here ends that game.
      unless room.has_a_live_socket? || admits_another_game?(socket, room_left_by_socket: room_of_screen(socket))
        send_to(socket, Envelope.new("full", room.code, body: EVERY_TABLE_FULL))
        return
      end
      # A socket is one screen: watching ends its last watch or seat.
      stop_watching(socket)
      unseat(socket, now, now_utc)
      watcher = Watcher.new("#{WATCHER_ID_PREFIX}#{Random::Secure.hex(WATCHER_ID_RANDOM_BYTES)}", socket, now)
      room.list_of_watchers << watcher
      @watcher_by_socket[socket.object_id] = {room, watcher}
      welcome_watcher(room, watcher)
      Log.info { "a watcher joined room #{room.code} (#{room.list_of_watchers.size} watching)" }
      host_seat = room.host_seat
      return unless host_seat
      renew_credentials_past_half_life(host_seat, room, now)
      send_to(host_seat.socket, Envelope.new("watcher_joined", room.code, watcher.watcher_identifier))
    end

    # Like a guest in a hostless room, a watcher gets the world from the host
    # that arrives, not from the relay.
    private def welcome_watcher(room : Room, watcher : Watcher) : Nil
      has_a_host = room.host_connected? || room.host_role_held?
      send_to(watcher.socket, Envelope.new("welcome", room.code, watcher.watcher_identifier, role: "watcher",
        body: has_a_host ? room.latest_world : "", world_order: has_a_host ? room.latest_world_order : 0_i64,
        webrtc: introduction_for(room), host_player_id: room.host_player_id, host_tenure: room.host_tenure))
    end

    # Ends *socket*'s watch, if it has one, and tells the host.
    private def stop_watching(socket : HTTP::WebSocket) : Nil
      watching = @watcher_by_socket.delete(socket.object_id)
      return unless watching
      room, watcher = watching
      return unless room.list_of_watchers.delete(watcher)
      if host_seat = room.host_seat
        send_to(host_seat.socket, Envelope.new("watcher_left", room.code, watcher.watcher_identifier))
      end
    end

    # A room the registry let go tells each of its watchers `no_room` and
    # frees them; a TV then asks again on its own timer.
    private def send_watchers_away(room : Room) : Nil
      room.list_of_watchers.each do |watcher|
        @watcher_by_socket.delete(watcher.socket.object_id)
        send_to(watcher.socket, Envelope.new("no_room", room.code))
      end
      room.list_of_watchers.clear
    end

    # Tells the host about every other phone and every watcher, so a new or
    # promoted host can open a direct link to each and knows which proved
    # their seats.
    private def introduce_everyone_to_host(room : Room) : Nil
      host_seat = room.host_seat
      return unless host_seat
      list_of_present = room.list_of_player_ids
      room.list_of_seats.each do |seat|
        next if seat == host_seat
        send_to(host_seat.socket, Envelope.new("peer_joined", room.code, seat.player_id, list_of_player_ids: list_of_present,
          seat_proven: seat.seat_proven?))
      end
      room.list_of_watchers.each do |watcher|
        send_to(host_seat.socket, Envelope.new("watcher_joined", room.code, watcher.watcher_identifier))
      end
    end

    # Tells everyone, watchers included, a guest arrived; only the host's
    # copy says whether it proved its seat.
    private def announce_arrival(room : Room, new_seat : Seat) : Nil
      list_of_present = room.list_of_player_ids
      room.list_of_seats.each do |seat|
        next if seat == new_seat
        is_host = seat.player_id == room.host_player_id
        send_to(seat.socket, Envelope.new("peer_joined", room.code, new_seat.player_id, list_of_player_ids: list_of_present,
          seat_proven: is_host && new_seat.seat_proven?))
      end
      message = Envelope.new("peer_joined", room.code, new_seat.player_id, list_of_player_ids: list_of_present).to_json
      room.list_of_watchers.each { |watcher| send_text(watcher.socket, message) }
    end

    private def introduction_for(room : Room) : WebrtcIntroduction
      WebrtcIntroduction.for_game(@webrtc_settings, room.code)
    end

    # Before the host offers a link, both ends get fresh ICE servers once
    # theirs are past half their life.
    private def renew_link_credentials(room : Room, host_seat : Seat, to_player_id : String, now : Time::Instant) : Nil
      renew_credentials_past_half_life(host_seat, room, now)
      renew_credentials_past_half_life(room.seat_for(to_player_id) || room.watcher_for(to_player_id), room, now)
    end

    private def renew_credentials_past_half_life(screen : Seat | Watcher | Nil, room : Room, now : Time::Instant) : Nil
      return unless screen
      half_life = {(@webrtc_settings.turn_credential_seconds // 2).seconds, MIN_TURN_CREDENTIAL_RENEWAL}.max
      return if now - screen.credentials_minted_at < half_life
      screen.credentials_minted_at = now
      # The TURN login carries a wall-clock expiry, so it is minted from Time.utc.
      send_to(screen.socket, Envelope.new("webrtc", room.code, webrtc: WebrtcIntroduction.for_game(@webrtc_settings, room.code, Time.utc)))
    end

    # Lets go of every room past its grace period; watchers never keep a
    # room, so each of its watchers hears `no_room`.
    private def drop_idle_rooms(now : Time::Instant) : Nil
      grace_period = @game_limits.room_grace_period
      list_of_dropped_rooms = [] of Room
      @room_by_code.reject! do |code, room|
        is_past = room.past_grace_period?(grace_period, now)
        if is_past
          Log.info { "room #{code} let go after its grace period" }
          list_of_dropped_rooms << room
        end
        is_past
      end
      list_of_dropped_rooms.each { |room| send_watchers_away(room) }
    end

    # Every seated guest and every watcher, over every room.
    private def each_guest_screen(& : Seat | Watcher ->) : Nil
      @room_by_code.each_value do |room|
        room.list_of_seats.each { |seat| yield seat unless seat.player_id == room.host_player_id }
        room.list_of_watchers.each { |watcher| yield watcher }
      end
    end

    private def sum_game_costs(except room_left_out : Room? = nil) : Float64
      @room_by_code.each_value.sum do |room|
        room == room_left_out ? 0.0 : @game_cost.cost_of_room(list_of_routes_in(room), relay_only_share_of(room))
      end
    end

    # The share of *room*'s own guests and watchers the relay feeds (1.0
    # while it has none). A socket that has closed but is not released yet
    # is left out.
    private def relay_only_share_of(room : Room) : Float64
      list_of_guests = room.list_of_seats.reject { |seat| seat.player_id == room.host_player_id || seat.socket.closed? }
      list_of_watchers = room.list_of_watchers.reject(&.socket.closed?)
      screen_count = list_of_guests.size + list_of_watchers.size
      return 1.0 if screen_count.zero?
      (list_of_guests.count(&.relay_feeds?) + list_of_watchers.count(&.relay_feeds?)) / screen_count
    end

    # The route of every open socket in *room*, seats and watchers alike.
    private def list_of_routes_in(room : Room) : Array(ListenerRoute)
      list_of_sockets = room.list_of_seats.map(&.socket) + room.list_of_watchers.map(&.socket)
      list_of_sockets.reject(&.closed?).map { |socket| listener_route_of(socket) }
    end

    private def listener_route_of(socket : HTTP::WebSocket) : ListenerRoute
      @listener_route_by_socket[socket.object_id]? || ListenerRoute::ProxiedRoute
    end

    # Under the active-game cap, and the running games plus one more at the
    # new-game price on *socket*'s route still fit the budget. A
    # *room_left_by_socket* whose last live socket is *socket* is left out of
    # both, because admitting *socket* elsewhere ends that game: its one slot
    # is not counted twice.
    private def admits_another_game?(socket : HTTP::WebSocket, room_left_by_socket : Room? = nil) : Bool
      room_ending = nil
      if room_left_by_socket && !room_left_by_socket.has_a_live_socket_other_than?(socket)
        room_ending = room_left_by_socket
      end
      if count_active_games(except: room_ending) >= @game_limits.max_active_games
        Log.info { "turned a game away: #{@game_limits.max_active_games} games are running" }
        return false
      end
      if sum_game_costs(except: room_ending) + @game_cost.cost_of_new_game(listener_route_of(socket)) > 1.0 + BUDGET_TOLERANCE
        Log.info { "turned a game away: the running games use the CPU budget" }
        return false
      end
      true
    end

    # Rooms with a live socket. A room whose every socket has closed but is
    # not released yet costs nothing and is not counted, so a phone or TV
    # coming back to it inside that window is admitted like a new game
    # instead of being counted twice at the cap.
    private def count_active_games(except room_left_out : Room? = nil) : Int32
      @room_by_code.count { |_, room| room != room_left_out && room.has_a_live_socket? }
    end

    # The room *socket* sits or watches in, if any.
    private def room_of_screen(socket : HTTP::WebSocket) : Room?
      if seated = @seat_by_socket[socket.object_id]?
        return seated[0]
      end
      if watching = @watcher_by_socket[socket.object_id]?
        return watching[0]
      end
      nil
    end

    # A socket with no noted address (specs, or a socket admitted without
    # one) counts under one shared key.
    private def network_key_of(socket : HTTP::WebSocket) : String
      @network_key_by_socket[socket.object_id]? || "unknown"
    end

    # A plain short id outside the relay's own watcher namespace.
    private def player_id_acceptable?(player_id : String) : Bool
      SCREEN_ID_PATTERN.matches?(player_id) && !player_id.starts_with?(WATCHER_ID_PREFIX)
    end

    private def valid_code?(code : String) : Bool
      code.size == CODE_LENGTH && code.each_char.all? { |letter| CODE_LETTERS.includes?(letter) }
    end

    private def fresh_code : String
      loop do
        code = String.build do |text|
          CODE_LENGTH.times { text << CODE_LETTERS[Random::Secure.rand(CODE_LETTERS.size)] }
        end
        return code unless @room_by_code.has_key?(code)
      end
    end

    private def refuse(socket : HTTP::WebSocket, code : String, reason : String) : Nil
      send_to(socket, Envelope.new("refused", code, body: reason))
    end

    # To every seated phone and watcher in *room*.
    private def send_to_room(room : Room, envelope : Envelope) : Nil
      message = envelope.to_json
      room.list_of_seats.each { |seat| send_text(seat.socket, message) }
      room.list_of_watchers.each { |watcher| send_text(watcher.socket, message) }
    end

    # To every seated phone but *sender_id*'s, and every watcher, in *room*.
    private def send_to_others(room : Room, sender_id : String, envelope : Envelope) : Nil
      message = envelope.to_json
      room.list_of_seats.each { |seat| send_text(seat.socket, message) unless seat.player_id == sender_id }
      room.list_of_watchers.each { |watcher| send_text(watcher.socket, message) }
    end

    private def send_to(socket : HTTP::WebSocket, envelope : Envelope) : Nil
      send_text(socket, envelope.to_json)
    end

    private def send_text(socket : HTTP::WebSocket, message : String) : Nil
      send_text(socket, message.to_slice)
    end

    # Sends *message* as one text frame. Amber's connections take the bytes
    # as they are, so one encoded message goes to every recipient; any other
    # socket (a spec's) gets a String.
    private def send_text(socket : HTTP::WebSocket, message : Bytes) : Nil
      return if socket.closed?
      if socket.is_a?(Amber::WebSockets::Connection)
        socket.send_text(message)
      else
        socket.send(String.new(message))
      end
    rescue ex : IO::Error
      Log.debug { "dropped a message to a closing socket: #{ex.message}" }
    end
  end
end

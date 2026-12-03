module AmberGameKit::Relay
  # Limits that keep one small server smooth while many games run at once.
  #
  # The defaults are here; a `game_limits:` section in
  # config/environments/<env>.yml overrides them, and so does
  # `AMBER_GAME_LIMITS_<FIELD>` in the environment (for example
  # `AMBER_GAME_LIMITS_MAX_ACTIVE_GAMES=40`). The game registers this type
  # with `AmberGameKit::Relay.register_settings`.
  struct GameLimits
    include YAML::Serializable

    # Games with at least one phone or TV connected. Starting one more past
    # this gets a `full` reply, and so does a phone or TV coming back to a
    # room nobody is in; joining a running game is always allowed.
    getter max_active_games : Int32 = 60
    # Rooms held in memory at once, empty ones in their grace period included.
    # Past it a new room gets `full`.
    getter max_rooms_in_memory : Int32 = 400
    # Phones one room seats.
    getter max_players_per_room : Int32 = 4
    # Each socket's steady message allowance, and how far past it a short
    # burst may go, over every kind together.
    getter messages_per_second : Int32 = 30
    getter message_burst : Int32 = 60
    # A socket that has this many messages dropped within one abuse window
    # is closed.
    getter dropped_messages_before_close : Int32 = 150
    getter abuse_window_seconds : Int32 = 10
    # The largest world the game saves, in bytes. The `snapshot` limit and the
    # `party_copy` and `copy_offer` limits derive from it (`MessageKindSet`).
    getter max_world_bytes : Int32 = 24_576
    # How long a room stays in memory once every screen has gone. Nothing is
    # written to disk: past this the room is gone, and the host phone reopens
    # it from its own save with its reopen token.
    getter room_grace_period_minutes : Int32 = 15
    # How long the host role waits for a host whose socket dropped while
    # another phone is seated (a page reload or a Wi-Fi blip). The host phone
    # that comes back inside it with its seat token keeps the role and nobody
    # hears of the gap; past it the next seated phone takes the role. 0 hands
    # the role over the moment the socket drops.
    getter host_handoff_grace_seconds : Int32 = 8
    # How long a host's reopen token stays good, and how often the relay hands
    # the current host a fresh one while the room is open.
    getter reopen_token_lifetime_hours : Int32 = 12
    getter reopen_token_reissue_minutes : Int32 = 60
    # How long a seat token stays good; the relay hands each phone a fresh
    # one whenever it takes its seat.
    getter seat_token_lifetime_hours : Int32 = 24 * 7
    # Per network (an IPv4 address or an IPv6 /64, see `ClientAddressRules`):
    # connections open at once, rooms opened per hour, and join codes named
    # per hour that had no room.
    getter max_connections_per_network : Int32 = 32
    getter max_new_rooms_per_network_per_hour : Int32 = 30
    getter max_wrong_join_codes_per_network_per_hour : Int32 = 20
    # Relay-wide, over every network: distinct join codes named per hour that
    # had no room (design 5.4 step 5). Past it a miss answers "try again in a
    # few minutes" until the hour rolls over; codes with a room still join.
    getter max_wrong_join_codes_per_hour : Int32 = 200
    # Watcher screens (TVs) one room lets watch at once, beside its players.
    # One more gets a `full` reply with body "every_screen_taken".
    getter max_watchers_per_room : Int32 = 4
    # Per-kind overrides of the `MessageKindSet` numbers, keyed by kind name.
    getter message_kind_overrides : Hash(String, MessageKindOverride) = {} of String => MessageKindOverride

    def initialize(@max_active_games = 60, @max_rooms_in_memory = 400, @max_players_per_room = 4,
                   @messages_per_second = 30, @message_burst = 60, @dropped_messages_before_close = 150,
                   @abuse_window_seconds = 10, @max_world_bytes = 24_576, @room_grace_period_minutes = 15,
                   @reopen_token_lifetime_hours = 12, @reopen_token_reissue_minutes = 60,
                   @seat_token_lifetime_hours = 24 * 7, @max_connections_per_network = 32,
                   @max_new_rooms_per_network_per_hour = 30, @max_wrong_join_codes_per_network_per_hour = 20,
                   @message_kind_overrides = {} of String => MessageKindOverride, @max_wrong_join_codes_per_hour = 200,
                   @host_handoff_grace_seconds = 8, @max_watchers_per_room = 4)
    end

    def room_grace_period : Time::Span
      room_grace_period_minutes.minutes
    end

    def host_handoff_grace : Time::Span
      host_handoff_grace_seconds.seconds
    end

    def reopen_token_lifetime : Time::Span
      reopen_token_lifetime_hours.hours
    end

    def reopen_token_reissue_interval : Time::Span
      reopen_token_reissue_minutes.minutes
    end

    def seat_token_lifetime : Time::Span
      seat_token_lifetime_hours.hours
    end
  end

  # New numbers for one message kind from `game_limits.message_kind_overrides`
  # in the environment YAML; a field left out keeps the kind's own number.
  struct MessageKindOverride
    include YAML::Serializable

    getter max_bytes : Int32? = nil
    getter messages_per_second : Float64? = nil
    getter burst : Int32? = nil

    def initialize(@max_bytes = nil, @messages_per_second = nil, @burst = nil)
    end
  end
end

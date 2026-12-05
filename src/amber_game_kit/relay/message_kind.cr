module AmberGameKit::Relay
  # Who may send a message kind. The relay drops a kind that arrives from the
  # wrong role.
  enum SenderRole
    Host
    Guest
    Any

    def allows?(is_hosting : Bool) : Bool
      case self
      in .host?  then is_hosting
      in .guest? then !is_hosting
      in .any?   then true
      end
    end
  end

  # Where the relay sends a message kind once it is accepted.
  enum Delivery
    # To the room's current host only.
    ToHost
    # To every other seated screen in the room.
    ToEveryoneElse
    # To every other seated screen the relay itself still feeds: a screen
    # that reported a working data channel in `rtc_status` gets the kind from
    # the host over that channel instead.
    ToEveryoneElseTheRelayFeeds
    # To the one screen `to_player_id` names. A guest may name only the host.
    ToAddressee
  end

  # Whether a kind sent to everyone else also reaches the room's watcher
  # screens (TVs). An addressed kind reaches the watcher it names either way.
  enum WatcherDelivery
    # Watchers never get the kind.
    Skipped
    # Watchers get the kind as a guest would, under the same delivery rule.
    LikeGuests
  end

  # Whose allowance a message kind spends.
  enum AllowanceScope
    # Each phone has its own allowance for the kind.
    PerScreen
    # The whole room shares one allowance for the kind.
    PerRoom
  end

  # One message kind the relay forwards: its name, the largest `body` it
  # carries, who may send it, where it goes (and whether watchers get it),
  # and how often. A kind whose
  # `messages_per_second` is 0 never refills, so `burst` is all it ever gets
  # for as long as the room is open (or the phone is seated, per screen).
  record MessageKind,
    name : String,
    max_bytes : Int32,
    sender_role : SenderRole,
    delivery : Delivery,
    messages_per_second : Float64,
    burst : Int32,
    allowance_scope : AllowanceScope = AllowanceScope::PerScreen,
    watcher_delivery : WatcherDelivery = WatcherDelivery::Skipped do
    # This kind with the numbers *override* names; the rest stay.
    def with_override(override : MessageKindOverride) : MessageKind
      copy_with(max_bytes: override.max_bytes || max_bytes,
        messages_per_second: override.messages_per_second || messages_per_second,
        burst: override.burst || burst)
    end
  end

  # The frozen set of message kinds one game's relay forwards: the kit's own
  # kinds and the game's. Built once in the game's relay initializer and
  # handed to `Registry.new`; nothing adds a kind afterwards.
  #
  # The kit's kinds and their limits (design section 3):
  # - `snapshot` (host to every screen the relay feeds, watchers included):
  #   the world, up to `max_world_bytes`, with its `world_order`.
  # - `action` (any screen to the host): one player's input.
  # - `position` (any screen to every screen the relay feeds, watchers
  #   included): one player's place on screen.
  # - `invite` (host to everyone): the invite panel's code and link.
  # - `party_copy` (host to everyone): the host's save for each guest, at
  #   most one per 30 s per room, with one more for the copy the old host
  #   sends at handoff.
  # - `direct_link_signal` (addressed, host and one screen): WebRTC offers,
  #   answers and ICE candidates (`DirectLinkSignal`).
  # - `copy_report` (guest to host): world id, change count and stints, with
  #   the room a party copy has beside its world for them.
  # - `copy_request` (addressed, host to one guest): the host's answer to a
  #   report, "send" (the host tapped "Play from theirs") or "keep".
  # - `copy_offer` (guest to host after the host's tap): the guest's save, at
  #   most one per phone per room open.
  struct MessageKindSet
    # A save travels inside a `SaveEnvelope` (world id, change count,
    # stints, sha256); this is room for that beside the world itself.
    SAVE_ENVELOPE_ALLOWANCE_BYTES = 4096
    # Room for the relay's own envelope fields around a body.
    RELAY_ENVELOPE_ALLOWANCE_BYTES = 4096
    # An offer or answer holds a whole SDP; a few kilobytes in practice.
    MAX_SIGNAL_BYTES       = 16_384
    MAX_POSITION_BYTES     =    200
    MAX_COPY_REQUEST_BYTES =    256
    LIST_OF_KIT_KIND_NAMES = %w[snapshot action position invite party_copy direct_link_signal copy_report copy_request copy_offer]
    # The kinds `Registry#handle` acts on itself before it looks a kind up
    # in the set. No game kind may take one of these names, so a message of
    # such a kind never reaches the fast path
    # (`Registry#pass_on_game_message_frame`) and both paths route it alike.
    LIST_OF_CONTROL_KIND_NAMES = %w[open join watch rtc_status rtc_open_time]

    class KindNameTaken < Error
    end

    getter max_world_bytes : Int32
    @kind_by_name : Hash(String, MessageKind)

    # The kit's kinds sized from *max_world_bytes*, then *list_of_game_kinds*,
    # then *overrides* (from `GameLimits#message_kind_overrides`). Raises
    # `KindNameTaken` when a game kind reuses a control kind's name, a kit
    # kind's name or another game kind's name.
    def initialize(@max_world_bytes : Int32, list_of_game_kinds : Array(MessageKind) = [] of MessageKind,
                   overrides : Hash(String, MessageKindOverride) = {} of String => MessageKindOverride)
      kind_by_name = MessageKindSet.list_of_kit_kinds(max_world_bytes).to_h { |kind| {kind.name, kind} }
      list_of_game_kinds.each do |kind|
        if LIST_OF_CONTROL_KIND_NAMES.includes?(kind.name)
          raise KindNameTaken.new("message kind #{kind.name.inspect} is a control kind the relay handles itself")
        end
        raise KindNameTaken.new("message kind #{kind.name.inspect} is already registered") if kind_by_name.has_key?(kind.name)
        kind_by_name[kind.name] = kind
      end
      overrides.each do |name, override|
        if kind = kind_by_name[name]?
          kind_by_name[name] = kind.with_override(override)
        end
      end
      @kind_by_name = kind_by_name
    end

    # The set a game builds from its `GameLimits`.
    def self.for_game(game_limits : GameLimits, list_of_game_kinds : Array(MessageKind) = [] of MessageKind) : self
      new(game_limits.max_world_bytes, list_of_game_kinds, game_limits.message_kind_overrides)
    end

    # The one place the `party_copy` (and `copy_offer`) size limit comes from.
    def self.party_copy_max_bytes(max_world_bytes : Int32) : Int32
      max_world_bytes + SAVE_ENVELOPE_ALLOWANCE_BYTES
    end

    def self.list_of_kit_kinds(max_world_bytes : Int32) : Array(MessageKind)
      party_copy_bytes = party_copy_max_bytes(max_world_bytes)
      [
        MessageKind.new("snapshot", max_world_bytes, SenderRole::Host, Delivery::ToEveryoneElseTheRelayFeeds, 20.0, 40,
          watcher_delivery: WatcherDelivery::LikeGuests),
        MessageKind.new("action", 2048, SenderRole::Any, Delivery::ToHost, 30.0, 60),
        MessageKind.new("position", MAX_POSITION_BYTES, SenderRole::Any, Delivery::ToEveryoneElseTheRelayFeeds, 20.0, 40,
          watcher_delivery: WatcherDelivery::LikeGuests),
        MessageKind.new("invite", 1024, SenderRole::Host, Delivery::ToEveryoneElse, 1.0, 3),
        MessageKind.new("party_copy", party_copy_bytes, SenderRole::Host, Delivery::ToEveryoneElse, 1.0 / 30, 2, AllowanceScope::PerRoom),
        MessageKind.new("direct_link_signal", MAX_SIGNAL_BYTES, SenderRole::Any, Delivery::ToAddressee, 20.0, 60),
        MessageKind.new("copy_report", SAVE_ENVELOPE_ALLOWANCE_BYTES, SenderRole::Guest, Delivery::ToHost, 1.0, 3),
        MessageKind.new("copy_request", MAX_COPY_REQUEST_BYTES, SenderRole::Host, Delivery::ToAddressee, 1.0, 3),
        MessageKind.new("copy_offer", party_copy_bytes, SenderRole::Guest, Delivery::ToHost, 0.0, 1),
      ]
    end

    # The kind whose name is *name_bytes*, or nil; makes no String.
    def kind_named?(name_bytes : Bytes) : MessageKind?
      @kind_by_name.each_value do |kind|
        return kind if kind.name.to_slice == name_bytes
      end
      nil
    end

    def []?(name : String) : MessageKind?
      @kind_by_name[name]?
    end

    def [](name : String) : MessageKind
      @kind_by_name[name]
    end

    def list_of_kind_names : Array(String)
      @kind_by_name.keys
    end

    def party_copy_max_bytes : Int32
      self["party_copy"].max_bytes
    end

    # The smallest WebSocket message limit that carries every kind: twice the
    # largest body (escaped JSON can double it) plus the relay envelope.
    def smallest_websocket_message_bytes : Int32
      largest_body = {@kind_by_name.each_value.max_of(&.max_bytes), party_copy_max_bytes}.max
      2 * largest_body + RELAY_ENVELOPE_ALLOWANCE_BYTES
    end

    # Raises `SettingsRefused` when *max_websocket_message_bytes* (Amber's
    # `params.max_websocket_message_bytes`) is under
    # `smallest_websocket_message_bytes`, so the relay refuses to boot rather
    # than cut saves off mid-game.
    def check_websocket_limit!(max_websocket_message_bytes : Int32) : self
      needed = smallest_websocket_message_bytes
      if max_websocket_message_bytes < needed
        raise SettingsRefused.new("params.max_websocket_message_bytes is #{max_websocket_message_bytes}; " \
                                  "the game's messages need at least #{needed} (2 x the largest kind, " \
                                  "#{party_copy_max_bytes} for party_copy, + #{RELAY_ENVELOPE_ALLOWANCE_BYTES})")
      end
      self
    end
  end
end

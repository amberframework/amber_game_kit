module AmberGameKit::Relay
  # Every message between a screen and the relay. The game's own data travels
  # inside `body` as an opaque string, so the relay never needs to know the
  # rules.
  #
  # Screens send the relay's control kinds (`open`, `join`, `watch`,
  # `rtc_status`, `rtc_open_time`) and the kinds in the game's
  # `MessageKindSet`. The relay sends `welcome` (role "host", "guest" or
  # "watcher"), `role`, `host_changed`, `peer_joined`, `peer_left`,
  # `watcher_joined` and `watcher_left` (to the host only), `screen_path`,
  # `reopen_token`, `webrtc`, `refused`, `full`, `no_room` and `seat_moved`
  # (this socket's player sat down on a newer socket; the relay then closes
  # this one), and passes each accepted game kind on under its own name with
  # `player_id` set to the sender.
  struct Envelope
    include JSON::Serializable

    getter kind : String
    getter code : String = ""
    getter player_id : String = ""
    getter to_player_id : String = ""
    getter role : String = ""
    getter body : String = ""
    # Who is seated (`welcome`, `peer_joined`, `peer_left`), or, in a
    # reopening `open`, the players the host's save holds.
    getter list_of_player_ids : Array(String) = [] of String
    getter webrtc : WebrtcIntroduction? = nil
    # Who hosts the room, in `welcome`, `role` and `host_changed`.
    getter host_player_id : String = ""
    # Each host term gets a higher number (in `welcome` and `role`).
    getter host_tenure : Int64 = 0
    # The world the phone opens or joins with (`open`), and the world the
    # room holds (`welcome`). Seat and reopen tokens are bound to it and to
    # the room code together.
    getter world_identifier : String = ""
    # Given only to the current host (`welcome` at open, `role` at handoff,
    # and `reopen_token` every reissue interval); an `open` that names a code
    # shows it to reopen that room.
    getter reopen_token : String = ""
    # Given to every seated phone in `welcome`; a later `join` shows it to
    # prove it held this player's seat in this room (this code and world).
    getter seat_token : String = ""
    # In `welcome` and the host's `peer_joined`: true when the phone showed
    # a seat token for this player in this room, so the host may give it
    # back a protected hero.
    @[JSON::Field(key: "seat_proven")]
    getter? seat_proven : Bool = false
    # The host's running count of the worlds it sends, on `snapshot` (and
    # `open`). The relay keeps the order of the latest world it holds and
    # sends it with that world in `welcome`, `role` and a fall-back
    # `snapshot`, so a screen that gets worlds over two paths (the relay and
    # a data channel) drops an older one, and a promoted host picks the newer.
    getter world_order : Int64 = 0
    # In every host `welcome`: how many milliseconds until the room's
    # `party_copy` allowance is full again (0: full), so a page that reopens
    # or rejoins its room on a fresh page, or is promoted through a welcome,
    # paces its copies from the relay's own bucket instead of an empty one or
    # `tookOverRoom`'s worst case (`PartyCopyPacer#roomAllowanceReported`).
    # Nil, and left out of the JSON, in every other envelope, so they keep
    # their bytes and a page tells a full room (0) from an older relay (no field).
    getter party_copy_refill_ms : UInt32? = nil

    def initialize(@kind, @code = "", @player_id = "", @to_player_id = "", @role = "", @body = "",
                   @list_of_player_ids = [] of String, @webrtc = nil, @host_player_id = "", @host_tenure = 0_i64,
                   @world_identifier = "", @reopen_token = "", @seat_token = "", @seat_proven = false,
                   @world_order = 0_i64, @party_copy_refill_ms = nil)
    end
  end
end

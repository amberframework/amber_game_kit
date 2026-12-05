module AmberGameKit::Mac
  # This Mac's place in a co-op room: its role, the room's code and world,
  # its tokens, who is seated, and what it refused. It owns the relay link,
  # answers each envelope through `AnswerRelayEnvelope` (the handlers of the
  # page, built on `web/kit/relay_link.js`), sends the hello on every open, and paces what a host
  # or guest sends. The game calls `advance(now_ms)` once per frame.
  #
  # The public methods under "Answers" are the steps the `Answer*` process
  # managers take; a game calls `host_room`, `join_room`, `leave_room`,
  # `advance`, `note_world_changed`, `offer_guest_input`,
  # `send_guest_action` and, from `will_quit`, `send_final_party_copy`.
  #
  # A host's party copies go through `PartyCopyPacer`, inside the relay's
  # per-room allowance: ordinary copies keep one in reserve, a held copy
  # goes once the allowance refills, a promotion counts the room's
  # allowance as spent, and the final copy on quit may spend the reserve.
  class RoomLink
    MAX_RESEATED_PLAYER_IDENTIFIERS = 64

    getter relay_link : RelayLink
    getter room_game : RoomGame
    getter relay_tokens : RelayTokens
    getter role = RoomRole::None
    getter code : String = ""
    getter world_identifier : String = ""
    # The identifier this Mac sits under in the room: its own, or the one
    # its kept guest seat names.
    getter player_identifier_in_room : String
    getter reopen_token : String = ""
    getter seat_token : String = ""
    getter list_of_seated_player_identifiers = [] of String
    getter welcome_count : Int32 = 0
    getter status_text : String = ""
    getter envelopes_refused_by_kind = {} of String => Int32
    getter envelopes_unanswered_by_kind = {} of String => Int32
    getter snapshots_received : Int32 = 0
    getter latest_world_body : String? = nil
    getter party_copy : Saves::SaveEnvelope? = nil
    getter adoption_outcome : Bridge::AdoptionOutcome? = nil
    getter? seat_proven : Bool = false
    getter? stopped : Bool = false
    getter party_copy_pacer : PartyCopyPacer = PartyCopyPacer.new

    @last_snapshot_at_ms = -Float64::INFINITY
    @last_party_copy_at_ms = -Float64::INFINITY
    @snapshot_owed = false
    @last_input_body : String? = nil
    @pending_input_body : String? = nil
    @last_input_at_ms = -Float64::INFINITY
    @input_unsent = false

    def initialize(*, @relay_link : RelayLink, @room_game : RoomGame, @relay_tokens : RelayTokens,
                   @relay_timing : RelayTiming, @relay_tokens_path : Path? = nil)
      @player_identifier_in_room = @relay_tokens.player_identifier
    end

    def player_identifier : String
      @relay_tokens.player_identifier
    end

    # Opens a room (reopening the one this Mac hosted, when it kept its tokens).
    def host_room(now_ms : Float64) : Nil
      @role = RoomRole::Host
      @player_identifier_in_room = player_identifier
      @world_identifier = @room_game.world_identifier
      if hosted_room = @relay_tokens.hosted_room
        @code = hosted_room.code
        @reopen_token = hosted_room.reopen_token
        @seat_token = hosted_room.seat_token
        @list_of_seated_player_identifiers = hosted_room.list_of_seated_player_identifiers.dup
      end
      start_link(now_ms)
    end

    # Joins room *code* (a whole code; `Invite::ReadJoinCode` checked it).
    def join_room(code : String, now_ms : Float64) : Nil
      @role = RoomRole::Guest
      @code = code
      @reopen_token = ""
      if guest_seat = @relay_tokens.guest_seat_by_code[code]?
        @player_identifier_in_room = guest_seat.player_identifier
        @seat_token = guest_seat.seat_token
      else
        @player_identifier_in_room = hosting_code?(code) ? MakePlayerIdentifier.new.perform : player_identifier
        @seat_token = ""
      end
      start_link(now_ms)
    end

    def leave_room : Nil
      @relay_link.stop
      @role = RoomRole::None
      @status_text = ""
      @room_game.show_room_change(self)
    end

    def advance(now_ms : Float64) : Nil
      @relay_link.seated_in_room_before = @role.guest? && (@welcome_count > 0 || !@seat_token.empty?)
      list_of_envelopes = @relay_link.advance(now_ms)
      show_link_state
      send_hello_when_owed
      list_of_envelopes.each { |envelope| AnswerRelayEnvelope.new(self, envelope, now_ms).perform }
      pace_host_sends(now_ms)
      send_input(now_ms) if @input_unsent
    end

    # The host's world changed in a way guests should see soon.
    def note_world_changed : Nil
      @snapshot_owed = true
    end

    # A guest's held input *body*, offered every frame: sent at most every
    # input_every_ms, and again every input_keep_alive_ms when unchanged.
    def offer_guest_input(body : String, now_ms : Float64) : Nil
      return unless @role.guest? && !@stopped
      same_body = body == (@pending_input_body || @last_input_body)
      return if same_body && now_ms - @last_input_at_ms < @relay_timing.input_keep_alive_ms
      @pending_input_body = body
      send_input(now_ms)
    end

    # A guest's one-off action, sent at once.
    def send_guest_action(body : String) : Bool
      return false unless @role.guest? && !@stopped
      @relay_link.send(Relay::Envelope.new("action", body: body))
    end

    # --- Answers: the steps the Answer* process managers take ---

    def count_refused(kind : String, reason : String) : Nil
      @envelopes_refused_by_kind[kind] = @envelopes_refused_by_kind.fetch(kind, 0) + 1
      Log.warn { "relay #{kind} refused: #{reason}" }
    end

    def count_unanswered(kind : String) : Nil
      @envelopes_unanswered_by_kind[kind] = @envelopes_unanswered_by_kind.fetch(kind, 0) + 1
    end

    def note_welcome(envelope : Relay::Envelope) : Nil
      @welcome_count += 1
      @seat_proven = envelope.seat_proven?
      remember_seated_players([@player_identifier_in_room] + envelope.list_of_player_ids)
    end

    def take_role(role : RoomRole) : Nil
      @role = role
    end

    def take_world_identifier(world_identifier : String) : Nil
      @world_identifier = world_identifier unless world_identifier.empty?
    end

    def take_code(code : String) : Nil
      @code = code unless code.empty?
    end

    def remember_seated_players(list_of_player_identifiers : Array(String)) : Nil
      @list_of_seated_player_identifiers = list_to_reseat(@list_of_seated_player_identifiers, list_of_player_identifiers)
    end

    # The room's world becomes this Mac's: answers whether the game adopted it.
    # The room's allowance for party copies may be spent by the host before
    # this Mac, so the pacer counts it as spent from *now_ms*.
    def adopt_room_world(kind : String, world_identifier : String, world_json : String, now_ms : Float64) : Bool
      @role = RoomRole::Host
      @party_copy_pacer.note_room_taken_over(now_ms)
      adoption = Bridge::RoomWorldAdoption.new(world_identifier, world_json, @party_copy)
      outcome = @room_game.adopt_room_world(adoption)
      @adoption_outcome = outcome
      if outcome.refused?
        count_refused(kind, "the game could not adopt the room's world")
        return false
      end
      @world_identifier = world_identifier
      true
    end

    # A world from a save or another host can hold players no longer seated:
    # the host parks every player still in its world who is neither seated
    # now nor playing on this Mac (the page's list of owners not seated).
    def park_players_not_seated(list_of_seated_now : Array(String)) : Nil
      list_of_local = @room_game.list_of_local_player_identifiers
      list_of_gone = @room_game.list_of_player_identifiers_in_world.reject do |in_world|
        list_of_seated_now.includes?(in_world) || list_of_local.includes?(in_world) || in_world == @player_identifier_in_room
      end
      park_players_who_left(list_of_gone.uniq)
    end

    def park_players_who_left(list_of_player_identifiers : Array(String)) : Nil
      return if list_of_player_identifiers.empty?
      @room_game.park_players_who_left(list_of_player_identifiers)
      @snapshot_owed = true
    end

    # Keeps the relay's tokens (an empty one leaves the kept one) and writes
    # the token file.
    def keep_tokens(*, reopen_token : String = "", seat_token : String = "") : Nil
      @reopen_token = reopen_token unless reopen_token.empty?
      @seat_token = seat_token unless seat_token.empty?
      @relay_tokens = tokens_after_this_change
      write_relay_tokens
    end

    def take_guest_snapshot(kind : String, body : String, now_ms : Float64) : Bool
      unless @room_game.take_snapshot(body, now_ms)
        count_refused(kind, "the world in the body could not be read")
        return false
      end
      @latest_world_body = body
      @snapshots_received += 1
      true
    end

    def keep_party_copy(save_envelope : Saves::SaveEnvelope) : Nil
      @party_copy = save_envelope
    end

    # The host seats this guest's player once it hears the guest's input.
    def send_forced_input(now_ms : Float64) : Nil
      @last_input_at_ms = -Float64::INFINITY
      send_input(now_ms, forced: true) if @pending_input_body || @last_input_body
    end

    def send_snapshot_now(now_ms : Float64) : Bool
      return false unless @role.host? && !@stopped
      @last_snapshot_at_ms = now_ms
      @snapshot_owed = false
      @relay_link.send(Relay::Envelope.new("snapshot", body: @room_game.world_json))
    end

    # An ordinary party copy: sent now when the pacer has room for it with
    # one kept in reserve, else held and sent once it has (answers false).
    def send_party_copy_now(now_ms : Float64) : Bool
      return false unless @role.host? && !@stopped && !@code.empty?
      @last_party_copy_at_ms = now_ms
      return false unless @party_copy_pacer.copy_due?(now_ms)
      send_party_copy(now_ms)
    end

    # The last party copy, when the app quits while hosting with others
    # seated: it may spend the copy the pacer kept in reserve, so the party
    # keeps this Mac's latest world. A game calls it from `will_quit`, then
    # gives the shim a moment to write it (`ShellRelaySocketOpener#wait_for_sends`).
    def send_final_party_copy(now_ms : Float64) : Bool
      return false unless @role.host? && !@stopped && !@code.empty? && others_seated?
      return false unless @party_copy_pacer.reserve_copy_due?(now_ms)
      send_party_copy(now_ms)
    end

    def show_status(text : String) : Nil
      @status_text = text
      @room_game.show_room_change(self)
    end

    def show_room_change : Nil
      @room_game.show_room_change(self)
    end

    # The relay moved this Mac's seat to another screen: it holds no role and
    # sends nothing more.
    def stop_for_seat_moved : Nil
      @stopped = true
      @role = RoomRole::None
      show_status("This game is open on another screen")
    end

    # --- Inside ---

    private def start_link(now_ms : Float64) : Nil
      @stopped = false
      @room_game.show_room_change(self)
      @relay_link.connect(now_ms)
    end

    private def hosting_code?(code : String) : Bool
      hosted_room = @relay_tokens.hosted_room
      !hosted_room.nil? && hosted_room.code == code
    end

    private def show_link_state : Nil
      text = case @relay_link.state
             when .connecting?       then "Relay connecting"
             when .offline?          then "Relay offline"
             when .waiting_for_host? then "Waiting for the host to come back"
             else                         return
             end
      @status_text = text
    end

    private def send_hello_when_owed : Nil
      return unless @relay_link.hello_owed?
      @relay_link.note_hello_sent
      SendRoomHello.new(self).perform
    end

    private def pace_host_sends(now_ms : Float64) : Nil
      return unless @role.host? && !@stopped
      if (@snapshot_owed || others_seated?) && now_ms - @last_snapshot_at_ms >= @relay_timing.snapshot_every_ms
        send_snapshot_now(now_ms)
      end
      if @party_copy_pacer.copy_waiting? || (others_seated? && now_ms - @last_party_copy_at_ms >= @relay_timing.party_copy_every_ms)
        send_party_copy_now(now_ms)
      end
    end

    private def send_party_copy(now_ms : Float64) : Bool
      body = @room_game.save_envelope_json(@code)
      return false unless body
      is_sent = @relay_link.send(Relay::Envelope.new("party_copy", body: body))
      @party_copy_pacer.note_copy_sent(now_ms) if is_sent
      is_sent
    end

    private def others_seated? : Bool
      list_of_local = @room_game.list_of_local_player_identifiers
      @list_of_seated_player_identifiers.any? do |seated|
        seated != @player_identifier_in_room && !list_of_local.includes?(seated)
      end
    end

    private def send_input(now_ms : Float64, forced : Bool = false) : Nil
      return unless @role.guest? && !@stopped
      if !forced && now_ms - @last_input_at_ms < @relay_timing.input_every_ms
        @input_unsent = true
        return
      end
      body = @pending_input_body || @last_input_body
      return unless body
      @relay_link.send(Relay::Envelope.new("action", body: body))
      @last_input_body = body
      @pending_input_body = nil
      @last_input_at_ms = now_ms
      @input_unsent = false
    end

    # The page's `listOfPlayerIdsToReseat`: well-spelled ids, latest last,
    # each once, the newest MAX_RESEATED_PLAYER_IDENTIFIERS.
    private def list_to_reseat(list_of_kept : Array(String), list_of_new : Array(String)) : Array(String)
      list_of_merged = list_of_kept.dup
      list_of_new.each do |player_identifier|
        next if player_identifier.empty?
        list_of_merged.delete(player_identifier)
        list_of_merged << player_identifier
      end
      list_of_merged.last(MAX_RESEATED_PLAYER_IDENTIFIERS)
    end

    private def tokens_after_this_change : RelayTokens
      if @role.host?
        @relay_tokens.with_hosted_room(HostedRoom.new(@code, @reopen_token, @seat_token, @list_of_seated_player_identifiers))
      elsif @role.guest? && !@code.empty?
        @relay_tokens.with_guest_seat(@code, GuestSeat.new(@player_identifier_in_room, @seat_token, Time.utc.to_unix_ms))
      else
        @relay_tokens
      end
    end

    private def write_relay_tokens : Nil
      relay_tokens_path = @relay_tokens_path
      return unless relay_tokens_path
      WriteRelayTokens.new(relay_tokens_path, @relay_tokens).perform
    rescue error : File::Error
      Log.error { "relay tokens not written to #{relay_tokens_path}: #{error.message}" }
    end
  end
end

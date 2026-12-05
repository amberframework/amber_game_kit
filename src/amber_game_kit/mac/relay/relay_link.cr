module AmberGameKit::Mac
  # The live connection to the co-op relay: the port of the kit page's
  # `web/kit/relay_link.js` (design section 2, "RelayLink rules"). It tries
  # the routes best first, falls back, demotes a route whose opens die young,
  # reconnects with backoff, rides out a relay restart for a seated guest,
  # and checks liveness after a wake or a long silence.
  #
  # Nothing here runs on its own: the game calls `advance(now_ms)` once per
  # frame, and every timer is measured on that clock. Only the current socket
  # is read, while it is open, closing or closed (the relay sends `seat_moved`
  # just before it closes); a socket the link replaces goes through
  # `AbandonSocket` first and is never read again.
  class RelayLink
    TLS_ROUTE_CONNECT_TIMEOUT_MS =   3_000.0
    RETRY_TLS_ROUTE_AFTER_MS     = 600_000.0
    FIRST_RETRY_MS               =     500.0
    MAX_RETRY_MS                 =   4_000.0
    WAIT_FOR_HOST_FIRST_RETRY_MS =     500.0
    WAIT_FOR_HOST_MAX_RETRY_MS   =   2_000.0
    # Amber's relay sends a text "ping" every 30 s, so a quiet socket past
    # this is worth a ping of our own.
    SILENCE_BEFORE_PING_MS = 45_000.0
    PONG_TIMEOUT_MS        =  5_000.0

    getter list_of_routes : Array(RelayRoute)
    getter list_of_route_attempts = [] of RouteAttempt
    getter counters = RelayLinkCounters.new
    getter state = RelayLinkState::Idle
    getter? seat_moved : Bool = false
    getter? wanting_open : Bool = false
    # True when the link opened a socket or a host wait asks for the hello
    # again; the room link sends it and calls `note_hello_sent`.
    getter? hello_owed : Bool = false
    # Set by the room link: this screen held a seat in the room (a welcome
    # this run or a kept seat token), so a `no_room` is waited out.
    property? seated_in_room_before : Bool = false

    @socket : RelaySocket? = nil
    @route_index = 0
    @connect_started_at_ms = 0.0
    @opened_at_ms : Float64? = nil
    @last_heard_at_ms = 0.0
    @ping_sent_at_ms : Float64? = nil
    @pongs_received_at_ping = 0
    @ping_reason = AbandonReason::PingTimeout
    @reconnect_at_ms : Float64? = nil
    @retry_ms = FIRST_RETRY_MS
    @remembered_route_name : String? = nil
    @remembered_at_ms = 0.0
    @short_lived_open_count_by_route = {} of String => Int32
    @seen_wake_count : Int64
    @host_wait_started_at_ms : Float64? = nil
    @host_wait_retry_ms = WAIT_FOR_HOST_FIRST_RETRY_MS
    @host_wait_hello_at_ms : Float64? = nil
    @has_given_up_waiting_for_host = false

    def initialize(*, @relay_socket_opener : RelaySocketOpener, @list_of_routes : Array(RelayRoute),
                   @max_message_bytes : Int32, @wait_for_host_ms : Int32)
      @seen_wake_count = @relay_socket_opener.wake_count
    end

    def open? : Bool
      socket = @socket
      !socket.nil? && socket.open?
    end

    def connect(now_ms : Float64) : Nil
      return if @seat_moved
      @wanting_open = true
      socket = @socket
      return if socket && (socket.open? || socket.status.state.connecting?)
      let_go_of_socket(AbandonReason::Stopped) if socket
      @state = RelayLinkState::Connecting
      open_route(first_route_index(now_ms), now_ms)
    end

    # Stops the link for good: no reconnect on close or wake.
    def stop : Nil
      @wanting_open = false
      @reconnect_at_ms = nil
      @host_wait_hello_at_ms = nil
      @state = RelayLinkState::Stopped unless @seat_moved
      let_go_of_socket(AbandonReason::Stopped)
    end

    def send(envelope : Relay::Envelope) : Bool
      socket = @socket
      return false unless socket && socket.open?
      socket.send_text(envelope.to_json)
    end

    def note_hello_sent : Nil
      @hello_owed = false
    end

    # The route a fresh connection starts on (nil before the first open).
    def remembered_route_name : String?
      @remembered_route_name
    end

    # Runs one frame of the link and answers the envelopes the current socket
    # received. A `seat_moved` is answered and stops the link; a `no_room`
    # being waited out is held back.
    def advance(now_ms : Float64) : Array(Relay::Envelope)
      notice_wakes(now_ms)
      list_of_envelopes = follow_the_current_socket(now_ms)
      send_hello_again_for_the_host_wait(now_ms)
      reconnect_when_due(now_ms)
      list_of_envelopes
    end

    # Reads what the current socket received before answering how it stands,
    # as the page hears `message` before `close`: a `seat_moved` (or a close
    # with SEAT_MOVED_CLOSE_CODE) stops the link, and only then is a close
    # answered with a reconnect.
    private def follow_the_current_socket(now_ms : Float64) : Array(Relay::Envelope)
      socket = @socket
      return [] of Relay::Envelope unless socket
      status = socket.status
      if status.state.connecting?
        fall_back_after_connect_timeout(now_ms)
        return [] of Relay::Envelope
      end
      # A socket that opened and closed again between two frames opened all
      # the same: it is judged by its lifetime, as the page judges it, but
      # owes no hello (it cannot carry one).
      note_open(now_ms, owes_hello: status.state.open?) if @opened_at_ms.nil? && (status.state.open? || status.has_opened?)
      list_of_envelopes = read_envelopes(socket, now_ms)
      return list_of_envelopes if @seat_moved
      if status.state.open?
        check_liveness(now_ms)
      elsif status.close_code == SEAT_MOVED_CLOSE_CODE
        list_of_envelopes << seat_moved_from_the_close_code
      elsif status.state.closed?
        answer_close(now_ms)
      end
      list_of_envelopes
    end

    # The relay closed the socket with SEAT_MOVED_CLOSE_CODE and its
    # `seat_moved` text never came: the close says the same thing.
    private def seat_moved_from_the_close_code : Relay::Envelope
      Log.info { "relay closed the socket with #{SEAT_MOVED_CLOSE_CODE} and no seat_moved text; stopping as seat_moved" }
      note_seat_moved
      Relay::Envelope.new("seat_moved")
    end

    private def first_route_index(now_ms : Float64) : Int32
      remembered = @list_of_routes.index { |route| route.name == @remembered_route_name } || 0
      return 0 if remembered > 0 && now_ms - @remembered_at_ms >= RETRY_TLS_ROUTE_AFTER_MS
      remembered
    end

    private def remember_route(name : String, now_ms : Float64) : Nil
      @remembered_route_name = name
      @remembered_at_ms = now_ms
    end

    private def open_route(index : Int32, now_ms : Float64) : Nil
      route = @list_of_routes[index]
      @route_index = index
      @opened_at_ms = nil
      @ping_sent_at_ms = nil
      @connect_started_at_ms = now_ms
      @socket = socket = @relay_socket_opener.open(route.url)
      return if socket
      @counters.no_free_slot += 1
      @list_of_route_attempts << RouteAttempt.new(route.name, "no_free_slot")
      Log.warn { "relay open of #{route.url} answered no socket (no_free_slot); backing off #{@retry_ms} ms" }
      go_offline_and_back_off(now_ms)
    end

    private def has_fallback? : Bool
      @route_index + 1 < @list_of_routes.size
    end

    private def fall_back_after_connect_timeout(now_ms : Float64) : Nil
      return unless has_fallback? && now_ms - @connect_started_at_ms >= TLS_ROUTE_CONNECT_TIMEOUT_MS
      fall_back("timeout", now_ms)
    end

    private def fall_back(outcome : String, now_ms : Float64) : Nil
      @list_of_route_attempts << RouteAttempt.new(@list_of_routes[@route_index].name, outcome)
      let_go_of_socket(AbandonReason::Fallback)
      open_route(@route_index + 1, now_ms)
    end

    private def note_open(now_ms : Float64, owes_hello : Bool = true) : Nil
      route = @list_of_routes[@route_index]
      @opened_at_ms = now_ms
      @last_heard_at_ms = now_ms
      @list_of_route_attempts << RouteAttempt.new(route.name, "open")
      remember_route(route.name, now_ms)
      @state = RelayLinkState::Online
      @hello_owed = owes_hello
    end

    private def answer_close(now_ms : Float64) : Nil
      @socket = nil
      return if @seat_moved
      opened_at_ms = @opened_at_ms
      if opened_at_ms.nil? && has_fallback?
        @list_of_route_attempts << RouteAttempt.new(@list_of_routes[@route_index].name, "failed")
        open_route(@route_index + 1, now_ms)
        return
      end
      if opened_at_ms
        judge_open_lifetime(now_ms - opened_at_ms, now_ms)
      else
        @list_of_route_attempts << RouteAttempt.new(@list_of_routes[@route_index].name, "failed")
      end
      go_offline_and_back_off(now_ms)
    end

    private def go_offline_and_back_off(now_ms : Float64) : Nil
      @socket = nil
      @state = RelayLinkState::Offline
      return unless @wanting_open
      @reconnect_at_ms = now_ms + @retry_ms
      @retry_ms = Math.min(@retry_ms * 2, MAX_RETRY_MS)
    end

    private def judge_open_lifetime(lived_ms : Float64, now_ms : Float64) : Nil
      route = @list_of_routes[@route_index]
      judge = JudgeOpenLifetime.new(lived_ms, @short_lived_open_count_by_route.fetch(route.name, 0), has_fallback?)
      verdict = judge.perform
      @short_lived_open_count_by_route[route.name] = judge.short_lived_open_count
      if verdict.long_lived?
        @retry_ms = FIRST_RETRY_MS
        return
      end
      @list_of_route_attempts << RouteAttempt.new(route.name, "short_lived")
      return unless verdict.demoted?
      @list_of_route_attempts << RouteAttempt.new(route.name, "demoted")
      remember_route(@list_of_routes[@route_index + 1].name, now_ms)
    end

    private def reconnect_when_due(now_ms : Float64) : Nil
      reconnect_at_ms = @reconnect_at_ms
      return unless reconnect_at_ms && now_ms >= reconnect_at_ms
      @reconnect_at_ms = nil
      connect(now_ms) if @wanting_open && !open?
    end

    private def let_go_of_socket(abandon_reason : AbandonReason) : Nil
      socket = @socket
      @socket = nil
      @opened_at_ms = nil
      @ping_sent_at_ms = nil
      AbandonSocket.new(socket, abandon_reason).perform if socket
    end

    private def read_envelopes(socket : RelaySocket, now_ms : Float64) : Array(Relay::Envelope)
      reader = ReadRelayTexts.new(socket, @max_message_bytes)
      list_of_read = reader.perform
      add_reader_counts(reader)
      heard_anything = !list_of_read.empty? || reader.server_pings_received > 0 || reader.texts_dropped > 0 ||
                       reader.texts_unreadable > 0 || reader.texts_oversized > 0
      @last_heard_at_ms = now_ms if heard_anything
      list_of_envelopes = [] of Relay::Envelope
      list_of_read.each do |envelope|
        count_received(envelope.kind)
        if envelope.kind == "seat_moved"
          note_seat_moved
          list_of_envelopes << envelope
          break
        end
        next if envelope.kind == "no_room" && keep_waiting_for_host?(now_ms)
        end_wait_for_host if envelope.kind == "welcome"
        list_of_envelopes << envelope
      end
      list_of_envelopes
    end

    private def add_reader_counts(reader : ReadRelayTexts) : Nil
      @counters.server_pings_received += reader.server_pings_received
      @counters.texts_dropped += reader.texts_dropped
      @counters.texts_unreadable += reader.texts_unreadable
      @counters.texts_oversized += reader.texts_oversized
    end

    private def count_received(kind : String) : Nil
      @counters.received_count_by_kind[kind] = @counters.received_count_by_kind.fetch(kind, 0_i64) + 1
    end

    # This screen's player sat down on a newer socket: the link stops for good.
    private def note_seat_moved : Nil
      @seat_moved = true
      stop
      @state = RelayLinkState::SeatMoved
    end

    # True while a `no_room` is being waited out (the relay restarted and the
    # host has not reopened yet); false once the wait is over.
    private def keep_waiting_for_host?(now_ms : Float64) : Bool
      return false if @has_given_up_waiting_for_host || !@seated_in_room_before
      started_at_ms = @host_wait_started_at_ms || now_ms
      @host_wait_started_at_ms = started_at_ms
      if now_ms - started_at_ms >= @wait_for_host_ms
        @has_given_up_waiting_for_host = true
        return false
      end
      @state = RelayLinkState::WaitingForHost
      @host_wait_hello_at_ms = now_ms + @host_wait_retry_ms
      @host_wait_retry_ms = Math.min(@host_wait_retry_ms * 2, WAIT_FOR_HOST_MAX_RETRY_MS)
      true
    end

    # A welcome ends any wait for the host; the next restart waits afresh.
    private def end_wait_for_host : Nil
      @host_wait_started_at_ms = nil
      @host_wait_retry_ms = WAIT_FOR_HOST_FIRST_RETRY_MS
      @host_wait_hello_at_ms = nil
      @has_given_up_waiting_for_host = false
      @state = RelayLinkState::Online if @state.waiting_for_host?
    end

    private def send_hello_again_for_the_host_wait(now_ms : Float64) : Nil
      hello_at_ms = @host_wait_hello_at_ms
      return unless hello_at_ms && now_ms >= hello_at_ms
      @host_wait_hello_at_ms = nil
      @hello_owed = true if open?
    end

    # A system wake: an open socket is pinged and replaced only when no pong
    # comes back; a link that wants to be open and is not connects now.
    private def notice_wakes(now_ms : Float64) : Nil
      wake_count = @relay_socket_opener.wake_count
      return if wake_count == @seen_wake_count
      @counters.wakes_seen += wake_count - @seen_wake_count
      @seen_wake_count = wake_count
      if open?
        send_ping(AbandonReason::Wake, now_ms)
      elsif @wanting_open && @socket.nil?
        @reconnect_at_ms = nil
        connect(now_ms)
      end
    end

    private def check_liveness(now_ms : Float64) : Nil
      if ping_sent_at_ms = @ping_sent_at_ms
        check_pong(ping_sent_at_ms, now_ms)
      elsif now_ms - @last_heard_at_ms >= SILENCE_BEFORE_PING_MS
        send_ping(AbandonReason::PingTimeout, now_ms)
      end
    end

    private def send_ping(abandon_reason : AbandonReason, now_ms : Float64) : Nil
      socket = @socket
      return unless socket
      @pongs_received_at_ping = socket.status.pongs_received
      socket.ping
      @counters.pings_sent += 1
      @ping_sent_at_ms = now_ms
      @ping_reason = abandon_reason
    end

    # Any pong the socket counted since the ping keeps it (the count, not a
    # clock, so the game's clock and the shim's never meet); none within
    # PONG_TIMEOUT_MS abandons it and connects again at once.
    private def check_pong(ping_sent_at_ms : Float64, now_ms : Float64) : Nil
      socket = @socket
      return unless socket
      if socket.status.pongs_received > @pongs_received_at_ping
        @counters.pongs_received += 1
        @ping_sent_at_ms = nil
        @last_heard_at_ms = now_ms
        return
      end
      return if now_ms - ping_sent_at_ms < PONG_TIMEOUT_MS
      @counters.pong_timeouts += 1
      Log.warn { "relay socket gave no pong in #{PONG_TIMEOUT_MS} ms; closing it with #{@ping_reason.value}" }
      let_go_of_socket(@ping_reason)
      @state = RelayLinkState::Offline
      connect(now_ms)
    end
  end
end

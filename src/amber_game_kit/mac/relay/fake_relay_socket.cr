module AmberGameKit::Mac
  # A relay socket a spec scripts: it opens, receives texts, answers pongs and
  # closes when the spec says so, and keeps what the link sent and how it
  # closed. In src (not spec/) so a game's own specs can run a `RoomLink`.
  #
  # It reads as the shim does: texts the relay sent before it closed the
  # socket stay readable after the close, and nothing is readable once the
  # Mac itself closed (abandoned) the socket.
  class FakeRelaySocket
    include RelaySocket

    getter url : String
    getter list_of_sent_texts = [] of String
    getter list_of_close_codes = [] of Int32
    getter ping_count : Int32 = 0
    getter? abandoned : Bool = false
    @state = RelaySocketState::Connecting
    @close_code = 0
    @last_pong_age_ms = -1
    @pongs_received = 0
    @has_opened = false
    @list_of_queued_texts = [] of String

    def initialize(@url : String)
    end

    def send_text(text : String) : Bool
      return false unless @state.open?
      @list_of_sent_texts << text
      true
    end

    def list_of_received_texts : Array(String)
      list_of_texts = @list_of_queued_texts
      @list_of_queued_texts = [] of String
      list_of_texts
    end

    def status : RelaySocketStatus
      RelaySocketStatus.new(@state, @close_code, 0, @state.closed? ? 0x0304 : 0, @last_pong_age_ms, @pongs_received, @has_opened)
    end

    def ping : Nil
      @ping_count += 1
    end

    def close(close_code : Int32) : Nil
      @list_of_close_codes << close_code
      @abandoned = true
      @list_of_queued_texts.clear
      return if @state.closed?
      @state = RelaySocketState::Closed
      @close_code = close_code
    end

    # The spec's side: the handshake finished.
    def open_now : Nil
      @state = RelaySocketState::Open
      @has_opened = true
    end

    # The spec's side: the relay sent *text* (lost once the Mac abandoned
    # the socket, as the shim empties an abandoned socket's queue).
    def receive(text : String) : Nil
      @list_of_queued_texts << text unless @abandoned
    end

    # The spec's side: the relay (or the network) closed the socket. Texts
    # already received stay readable.
    def close_from_relay(close_code : Int32 = 1006) : Nil
      @state = RelaySocketState::Closed
      @close_code = close_code
    end

    # The spec's side: the relay is closing the socket (the shim heard the
    # close frame; the task has not finished).
    def start_closing_from_relay(close_code : Int32 = 1006) : Nil
      @state = RelaySocketState::Closing
      @close_code = close_code
    end

    # The spec's side: one pong arrived.
    def answer_pong : Nil
      @pongs_received += 1
      @last_pong_age_ms = 0
    end

    # The envelopes the link sent, parsed.
    def list_of_sent_envelopes : Array(Relay::Envelope)
      @list_of_sent_texts.map { |text| Relay::Envelope.from_json(text) }
    end
  end
end

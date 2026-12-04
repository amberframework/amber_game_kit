module AmberGameKit::Mac
  # A relay socket a spec scripts: it opens, receives texts, answers pongs and
  # closes when the spec says so, and keeps what the link sent and how it
  # closed. In src (not spec/) so a game's own specs can drive a `RoomLink`.
  class FakeRelaySocket
    include RelaySocket

    getter url : String
    getter list_of_sent_texts = [] of String
    getter list_of_close_codes = [] of Int32
    getter ping_count : Int32 = 0
    @state = RelaySocketState::Connecting
    @close_code = 0
    @last_pong_age_ms = -1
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
      RelaySocketStatus.new(@state, @close_code, 0, @state.closed? ? 0x0304 : 0, @last_pong_age_ms, 0)
    end

    def ping : Nil
      @ping_count += 1
    end

    def close(close_code : Int32) : Nil
      @list_of_close_codes << close_code
      @list_of_queued_texts.clear
      return if @state.closed?
      @state = RelaySocketState::Closed
      @close_code = close_code
    end

    # The spec's side: the handshake finished.
    def open_now : Nil
      @state = RelaySocketState::Open
    end

    # The spec's side: the relay sent *text*.
    def receive(text : String) : Nil
      @list_of_queued_texts << text
    end

    # The spec's side: the relay (or the network) closed the socket.
    def close_from_relay(close_code : Int32 = 1006) : Nil
      @state = RelaySocketState::Closed
      @close_code = close_code
    end

    # The spec's side: a pong arrived *age_ms* ago.
    def answer_pong(age_ms : Int32 = 0) : Nil
      @last_pong_age_ms = age_ms
    end

    # The envelopes the link sent, parsed.
    def list_of_sent_envelopes : Array(Relay::Envelope)
      @list_of_sent_texts.map { |text| Relay::Envelope.from_json(text) }
    end
  end
end

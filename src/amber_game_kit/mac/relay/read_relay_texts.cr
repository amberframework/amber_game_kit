module AmberGameKit::Mac
  # When a frame starts, then every text the current socket queued is read
  # into envelopes: the relay's text "ping" is counted, a text that is not an
  # envelope or is larger than the relay allows is counted and dropped.
  struct ReadRelayTexts
    getter server_pings_received : Int64 = 0
    getter texts_dropped : Int64 = 0
    getter texts_unreadable : Int64 = 0
    getter texts_oversized : Int64 = 0

    def initialize(@socket : RelaySocket, @max_message_bytes : Int32)
    end

    def perform : Array(Relay::Envelope)
      list_of_envelopes = [] of Relay::Envelope
      @socket.list_of_received_texts.each do |text|
        if envelope = read_envelope(text)
          list_of_envelopes << envelope
        end
      end
      list_of_envelopes
    end

    private def read_envelope(text : String) : Relay::Envelope?
      if text.bytesize > @max_message_bytes
        @texts_oversized += 1
        return nil
      end
      if text == "ping"
        @server_pings_received += 1
        return nil
      end
      unless text.starts_with?('{')
        @texts_dropped += 1
        return nil
      end
      Relay::Envelope.from_json(text)
    rescue JSON::ParseException
      @texts_unreadable += 1
      nil
    end
  end
end

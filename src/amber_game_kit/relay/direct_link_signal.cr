module AmberGameKit::Relay
  # The body of a `direct_link_signal` message: one step of opening a WebRTC
  # data channel between the host and one other phone. The relay only
  # introduces the two ends; one end is always the host.
  struct DirectLinkSignal
    include JSON::Serializable

    LIST_OF_SIGNALS = %w[offer answer candidate]

    # "offer", "answer" or "candidate".
    getter signal : String
    # The SDP or the ICE candidates, opaque to the relay.
    getter data : String = ""

    def initialize(@signal : String, @data : String = "")
    end

    # The signal in *body*, or nil when *body* is not one.
    def self.from_body?(body : String) : self?
      direct_link_signal = from_json(body)
      LIST_OF_SIGNALS.includes?(direct_link_signal.signal) ? direct_link_signal : nil
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    def offer? : Bool
      signal == "offer"
    end
  end
end

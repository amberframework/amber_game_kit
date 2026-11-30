module AmberGameKit::Relay
  # How one guest or TV screen reaches its host, as the screen last reported
  # it in an `rtc_status` envelope. Until it reports, it is `RelayOnly`.
  enum ConnectionPath
    # A data channel over host or server-reflexive candidates.
    Direct
    # A data channel through a TURN server (relay candidates).
    Turn
    # Everything through this relay's WebSocket.
    RelayOnly

    def self.from_status(status : String) : self?
      case status
      when "direct"    then Direct
      when "turn"      then Turn
      when "websocket" then RelayOnly
      end
    end

    def data_channel? : Bool
      direct? || turn?
    end
  end
end

module AmberGameKit::Relay
  # The expiry that leads both `SeatToken` and `ReopenToken`: Unix seconds
  # before the dot, written by the relay with no sign and no leading zero.
  module TokenExpiry
    # Plain digits only, so each token has exactly one spelling.
    EXPIRY_PATTERN = /\A[1-9][0-9]{0,18}\z/

    # The expiry *expiry_text* names, or nil when it is not spelled the way
    # the relay writes one.
    def self.parse?(expiry_text : String) : Int64?
      return nil unless EXPIRY_PATTERN.matches?(expiry_text)
      expiry_text.to_i64?
    end
  end
end

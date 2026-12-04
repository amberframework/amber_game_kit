module AmberGameKit::Mac
  # When a relay token ("<expiry unix seconds>.<signature>") is read, then
  # its expiry is the digits before the first dot, spelled the way the relay
  # writes one (`Relay::TokenExpiry`: a digit 1 to 9 and up to 18 more
  # digits); nil otherwise. Checked byte by byte, so PCRE2 stays out of the Mac link.
  struct ReadTokenExpiry
    MAX_DIGIT_COUNT = 19

    def initialize(@token : String)
    end

    # Unix seconds, or nil.
    def perform : Int64?
      dot_index = @token.index('.')
      return nil unless dot_index
      expiry_text = @token[0, dot_index]
      return nil unless spelled_as_the_relay_writes_it?(expiry_text)
      expiry_text.to_i64?
    end

    private def spelled_as_the_relay_writes_it?(expiry_text : String) : Bool
      return false if expiry_text.empty? || expiry_text.bytesize > MAX_DIGIT_COUNT
      return false if expiry_text.byte_at(0) == '0'.ord
      expiry_text.each_byte.all? { |byte| '0'.ord <= byte <= '9'.ord }
    end
  end
end

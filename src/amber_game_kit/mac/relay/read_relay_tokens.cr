module AmberGameKit::Mac
  # When the app starts, then this Mac's relay tokens are read from *path*: a
  # missing or unreadable file gives a fresh player identifier, and a guest
  # seat whose seat token has expired (or, with no readable expiry, that was
  # kept more than GUEST_SEAT_LIFETIME_MS ago) is dropped, as the page's
  # `readGuestSeat` does.
  struct ReadRelayTokens
    GUEST_SEAT_LIFETIME_MS     = 7_i64 * 24 * 60 * 60 * 1000
    MAX_PLAYER_IDENTIFIER_SIZE = 32
    CODE_LETTER_COUNT          =  4

    def initialize(@path : Path, @now_unix_ms : Int64)
    end

    def perform : RelayTokens
      relay_tokens = read_the_file
      return RelayTokens.new(MakePlayerIdentifier.new.perform) unless relay_tokens
      return RelayTokens.new(MakePlayerIdentifier.new.perform) unless spelled_as_a_player_identifier?(relay_tokens.player_identifier)
      drop_dead_guest_seats(relay_tokens)
    end

    private def read_the_file : RelayTokens?
      return nil unless File.exists?(@path)
      RelayTokens.from_json(File.read(@path))
    rescue error : JSON::ParseException | File::Error
      Log.warn { "relay tokens at #{@path} unreadable (#{error.message}); starting fresh" }
      nil
    end

    private def drop_dead_guest_seats(relay_tokens : RelayTokens) : RelayTokens
      live_guest_seat_by_code = relay_tokens.guest_seat_by_code.select do |code, guest_seat|
        spelled_as_a_code?(code) && spelled_as_a_player_identifier?(guest_seat.player_identifier) && live?(guest_seat)
      end
      RelayTokens.new(relay_tokens.player_identifier, relay_tokens.hosted_room, live_guest_seat_by_code, relay_tokens.last_code)
    end

    private def live?(guest_seat : GuestSeat) : Bool
      if expiry_seconds = ReadTokenExpiry.new(guest_seat.seat_token).perform
        return @now_unix_ms // 1000 < expiry_seconds
      end
      guest_seat.kept_at > @now_unix_ms - GUEST_SEAT_LIFETIME_MS
    end

    private def spelled_as_a_code?(code : String) : Bool
      code.bytesize == CODE_LETTER_COUNT && code.each_byte.all? { |byte| 'A'.ord <= byte <= 'Z'.ord }
    end

    # The relay's spelling: 1 to 32 of lowercase letters, digits and dashes.
    private def spelled_as_a_player_identifier?(player_identifier : String) : Bool
      return false if player_identifier.empty? || player_identifier.bytesize > MAX_PLAYER_IDENTIFIER_SIZE
      player_identifier.each_byte.all? do |byte|
        ('a'.ord <= byte <= 'z'.ord) || ('0'.ord <= byte <= '9'.ord) || byte == '-'.ord
      end
    end
  end
end

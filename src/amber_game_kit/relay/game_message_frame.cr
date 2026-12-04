module AmberGameKit::Relay
  # A game message read in place from the bytes of its WebSocket frame, so
  # the relay can check and forward a `position` or `snapshot` without
  # making a String, an `Envelope` or a JSON parser for it.
  #
  # It reads one narrow form of envelope: a JSON object whose members are
  # `kind`, `code`, `player_id`, `to_player_id` and `body` as strings and
  # `world_order` as an integer, each at most once, with keys and values in
  # ASCII and no `\u` escapes. Anything else (other members, other value
  # types, non-ASCII text, a malformed object) is not read here: `parse?`
  # returns nil and the relay reads the message as an `Envelope`, as it
  # always has. Every field is a view of the frame, valid only while the
  # frame is. A `world_order` of Int64::MIN is left to `Envelope` too.
  #
  # Its correctness check is `spec/relay/game_message_frame_differential_spec.cr`:
  # over generated and fuzzed messages it must read exactly the messages in
  # this form and read every field as `Envelope.from_json` does. Change the
  # reader only with that spec green (AC11 ruling, 2026-12-04: this reader and
  # `OutgoingGameMessage` stay hand-written and typed on the hot path).
  #
  # ```
  # frame = GameMessageFrame.parse?(%({"kind":"position","code":"ABCD","body":"[1,2]"}).to_slice)
  # frame.try(&.body_bytesize) # => 5
  # ```
  struct GameMessageFrame
    # The kind, as its bytes.
    getter kind : Bytes
    # `to_player_id`, still JSON-escaped (empty when absent).
    getter escaped_to_player_id : Bytes
    # The body as it appears inside its JSON string, still escaped, so it
    # can be written into another JSON string unchanged.
    getter escaped_body : Bytes
    # The body's length once unescaped, as `Envelope#body.bytesize` counts it.
    getter body_bytesize : Int32
    getter world_order : Int64

    def initialize(@kind, @escaped_to_player_id, @escaped_body, @body_bytesize, @world_order)
    end

    # The frame read as a game message, or nil when it is not in the narrow
    # form above.
    def self.parse?(payload : Bytes) : GameMessageFrame?
      Reader.new(payload).read_frame?
    end

    # A one-pass reader over the frame's bytes; every method that meets
    # anything outside the narrow form returns nil.
    private struct Reader
      @position = 0

      def initialize(@payload : Bytes)
      end

      def read_frame? : GameMessageFrame?
        kind = Bytes.empty
        escaped_to_player_id = Bytes.empty
        escaped_body = Bytes.empty
        body_bytesize = 0
        world_order = 0_i64
        has_kind = false
        list_of_members_seen = 0
        skip_whitespace
        return nil unless take?('{'.ord)
        skip_whitespace
        return nil if take?('}'.ord)
        loop do
          key = read_string?
          return nil unless key
          skip_whitespace
          return nil unless take?(':'.ord)
          skip_whitespace
          member = member_bit(key[0])
          return nil if member.zero? || list_of_members_seen & member != 0
          list_of_members_seen |= member
          if member == WORLD_ORDER_MEMBER
            number = read_integer?
            return nil unless number
            world_order = number
          else
            text = read_string?
            return nil unless text
            escaped_text, unescaped_bytesize = text
            case member
            when KIND_MEMBER
              return nil if unescaped_bytesize != escaped_text.size
              kind = escaped_text
              has_kind = true
            when TO_PLAYER_ID_MEMBER
              escaped_to_player_id = escaped_text
            when BODY_MEMBER
              escaped_body = escaped_text
              body_bytesize = unescaped_bytesize
            end
          end
          skip_whitespace
          next if take?(','.ord) && skip_whitespace
          return nil unless take?('}'.ord)
          break
        end
        skip_whitespace
        return nil unless @position == @payload.size && has_kind
        GameMessageFrame.new(kind, escaped_to_player_id, escaped_body, body_bytesize, world_order)
      end

      KIND_MEMBER         =  1
      CODE_MEMBER         =  2
      PLAYER_ID_MEMBER    =  4
      TO_PLAYER_ID_MEMBER =  8
      BODY_MEMBER         = 16
      WORLD_ORDER_MEMBER  = 32

      # The member bit a key names (0 for any other key). Keys hold no
      # escapes, so the escaped bytes are the key.
      private def member_bit(key : Bytes) : Int32
        case key
        when "kind".to_slice         then KIND_MEMBER
        when "code".to_slice         then CODE_MEMBER
        when "player_id".to_slice    then PLAYER_ID_MEMBER
        when "to_player_id".to_slice then TO_PLAYER_ID_MEMBER
        when "body".to_slice         then BODY_MEMBER
        when "world_order".to_slice  then WORLD_ORDER_MEMBER
        else                              0
        end
      end

      # A JSON string at the reader: {its escaped bytes, its unescaped size}.
      # ASCII only; the escapes \" \ \/ \b \f \n \r \t.
      private def read_string? : {Bytes, Int32}?
        return nil unless take?('"'.ord)
        start = @position
        escape_count = 0
        while @position < @payload.size
          byte = @payload[@position]
          if byte == '"'.ord
            text = @payload[start, @position - start]
            @position += 1
            return {text, text.size - escape_count}
          elsif byte == '\\'.ord
            escaped = @payload[@position + 1]?
            return nil unless escaped && escaped.in?(ESCAPED_LETTERS)
            escape_count += 1
            @position += 2
          elsif byte < 0x20 || byte >= 0x80
            return nil
          else
            @position += 1
          end
        end
        nil
      end

      ESCAPED_LETTERS = {'"'.ord.to_u8, '\\'.ord.to_u8, '/'.ord.to_u8, 'b'.ord.to_u8, 'f'.ord.to_u8,
                         'n'.ord.to_u8, 'r'.ord.to_u8, 't'.ord.to_u8}

      # A JSON integer within Int64, with no fraction or exponent.
      private def read_integer? : Int64?
        is_negative = take?('-'.ord)
        start = @position
        value = 0_i64
        while (byte = @payload[@position]?) && byte.unsafe_chr.ascii_number?
          digit = (byte - '0'.ord).to_i64
          return nil if value > (Int64::MAX - digit) // 10
          value = value * 10 + digit
          @position += 1
        end
        digit_count = @position - start
        return nil if digit_count.zero? || (digit_count > 1 && @payload[start] == '0'.ord)
        return nil if (next_byte = @payload[@position]?) && next_byte.unsafe_chr.in?('.', 'e', 'E')
        is_negative ? -value : value
      end

      private def take?(byte : Int32) : Bool
        return false unless @payload[@position]? == byte
        @position += 1
        true
      end

      private def skip_whitespace : Bool
        while (byte = @payload[@position]?) && byte.unsafe_chr.in?(' ', '\t', '\n', '\r')
          @position += 1
        end
        true
      end
    end
  end
end

module AmberGameKit::Invite
  # The room code a player typed or pasted, or nil when the entry is not one,
  # so nothing is sent and no wrong-code allowance is spent.
  #
  # A pasted link (text containing `join=`) is read like the page's
  # `joinCodeFromLocation`: the query's first `join` value, decoded like
  # URLSearchParams, through `sanitizeCode`, accepted only at four letters.
  # Typed text loses its spaces and dashes, is upper-cased and is accepted
  # only as a whole code (the page's `isWholeCode`). Hand-written character
  # checks and no regular expressions, so the Mac link stays free of PCRE2.
  class ReadJoinCode
    CODE_LETTERS = "BCDFGHJKLMNPQRSTVWXZ"
    CODE_LENGTH  = 4

    def initialize(@text : String)
    end

    def perform : String?
      if @text.includes?("join=")
        read_code_from_link
      else
        read_typed_code
      end
    end

    private def read_typed_code : String?
      compacted = String.build do |io|
        @text.each_char { |char| io << char unless char.whitespace? || char == '-' }
      end
      code = compacted.upcase
      return nil unless code.size == CODE_LENGTH
      return nil unless code.each_char.all? { |char| CODE_LETTERS.includes?(char) }
      code
    end

    private def read_code_from_link : String?
      join_value = first_join_value_in_query
      return nil if join_value.nil?
      code = sanitize_code(join_value)
      code.size == CODE_LENGTH ? code : nil
    end

    # The page's sanitizeCode: upper-cases, keeps only alphabet letters, keeps four.
    private def sanitize_code(text : String) : String
      kept_letters = String.build do |io|
        text.upcase.each_char { |char| io << char if CODE_LETTERS.includes?(char) }
      end
      kept_letters[0, Math.min(CODE_LENGTH, kept_letters.size)]
    end

    # URLSearchParams(location.search).get("join"): the query runs from the
    # first `?` to the first `#`; pairs split on `&`, then at the first `=`.
    private def first_join_value_in_query : String?
      question_index = @text.index('?')
      query = question_index ? @text[(question_index + 1)..] : @text
      fragment_index = query.index('#')
      query = query[0, fragment_index] if fragment_index
      query.split('&').each do |pair|
        equals_index = pair.index('=')
        key = equals_index ? pair[0, equals_index] : pair
        next unless decode_form_component(key) == "join"
        return equals_index ? decode_form_component(pair[(equals_index + 1)..]) : ""
      end
      nil
    end

    # application/x-www-form-urlencoded decoding as URLSearchParams does it:
    # `+` is a space, `%XX` is a byte, a `%` without two hex digits stays.
    private def decode_form_component(component : String) : String
      list_of_bytes = component.to_slice
      decoded_bytes = IO::Memory.new
      index = 0
      while index < list_of_bytes.size
        byte = list_of_bytes[index]
        has_two_more_bytes = index + 2 < list_of_bytes.size
        high_digit = has_two_more_bytes ? hex_value(list_of_bytes[index + 1]) : nil
        low_digit = has_two_more_bytes ? hex_value(list_of_bytes[index + 2]) : nil
        if byte == '%'.ord && high_digit && low_digit
          decoded_bytes.write_byte((high_digit * 16 + low_digit).to_u8)
          index += 3
        else
          decoded_bytes.write_byte(byte == '+'.ord ? ' '.ord.to_u8 : byte)
          index += 1
        end
      end
      String.new(decoded_bytes.to_slice).scrub
    end

    private def hex_value(byte : UInt8) : Int32?
      byte.unsafe_chr.to_i?(16)
    end
  end
end

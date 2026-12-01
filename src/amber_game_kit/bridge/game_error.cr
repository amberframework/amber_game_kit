module AmberGameKit::Bridge
  # Why the last refused export call was refused: the export, the class of the
  # exception game code raised under it, and its message cut to at most
  # `MAX_MESSAGE_BYTES` bytes on a character boundary. The `<prefix>_last_error`
  # export answers it as JSON, so a game author sees the cause of a refusal.
  struct GameError
    include JSON::Serializable

    MAX_MESSAGE_BYTES = 200

    getter export_name : String
    getter error_class : String
    getter message : String

    def initialize(@export_name : String, @error_class : String, @message : String)
    end

    def self.from_exception(export_name : String, error : Exception) : GameError
      new(export_name, error.class.name, message_within_limit(error.message || ""))
    end

    # *text* when it fits in `MAX_MESSAGE_BYTES`, else its longest prefix of
    # whole characters that does.
    def self.message_within_limit(text : String) : String
      return text if text.bytesize <= MAX_MESSAGE_BYTES
      String.build do |kept|
        byte_count = 0
        text.each_char do |letter|
          byte_count += letter.bytesize
          break if byte_count > MAX_MESSAGE_BYTES
          kept << letter
        end
      end
    end
  end
end

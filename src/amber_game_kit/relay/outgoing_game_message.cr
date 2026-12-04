module AmberGameKit::Relay
  # The envelope the relay passes on for a game message read as a
  # `GameMessageFrame`, written into one buffer the registry reuses for every
  # message, so the same bytes go to every recipient and nothing is
  # allocated once the buffer has grown to the largest message.
  #
  # The bytes are those `Envelope.new(kind, code, player_id,
  # to_player_id: ..., body: ..., world_order: ...).to_json` writes for the
  # same values (the body and `to_player_id` keep the sender's escaping).
  class OutgoingGameMessage
    @buffer = IO::Memory.new

    # Writes the envelope and returns a view of it, valid until the next call.
    def write(kind_name : String, code : String, sender_player_id : String, frame : GameMessageFrame,
              world_order : Int64) : Bytes
      buffer = @buffer
      buffer.clear
      buffer << %({"kind":)
      write_json_string(kind_name)
      buffer << %(,"code":)
      write_json_string(code)
      buffer << %(,"player_id":)
      write_json_string(sender_player_id)
      buffer << %(,"to_player_id":")
      buffer.write(frame.escaped_to_player_id)
      buffer << %(","role":"","body":")
      buffer.write(frame.escaped_body)
      buffer << %(","list_of_player_ids":[],"host_player_id":"","host_tenure":0,"world_identifier":"",) \
                %("reopen_token":"","seat_token":"","seat_proven":false,"world_order":)
      buffer << world_order
      buffer << '}'
      buffer.to_slice
    end

    # Writes *text* as a JSON string as `String#to_json` does, without
    # allocating.
    private def write_json_string(text : String) : Nil
      buffer = @buffer
      buffer << '"'
      text.each_byte do |byte|
        case byte
        when '"'.ord  then buffer << %(\\")
        when '\\'.ord then buffer << %(\\\\)
        when '\n'.ord then buffer << %(\\n)
        when '\r'.ord then buffer << %(\\r)
        when '\t'.ord then buffer << %(\\t)
        when '\b'.ord then buffer << %(\\b)
        when '\f'.ord then buffer << %(\\f)
        when .< 0x20
          buffer << %(\\u00)
          buffer << HEX_DIGITS[byte >> 4] << HEX_DIGITS[byte & 0x0f]
        else
          buffer.write_byte(byte)
        end
      end
      buffer << '"'
    end

    HEX_DIGITS = "0123456789abcdef"
  end
end

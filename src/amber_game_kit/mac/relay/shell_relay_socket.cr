module AmberGameKit::Mac
  # A relay socket in the shim (mac/native/game_shell_relay.m), read once per
  # frame on the main thread. A text larger than the poll buffer grows the
  # buffer to fit, up to the shim's 1 MiB message limit; a text larger than
  # that is dropped and counted in `texts_dropped_as_too_large`.
  class ShellRelaySocket
    include RelaySocket

    INITIAL_BUFFER_BYTES = 65_536

    getter socket_identifier : Int32
    getter texts_dropped_as_too_large : Int64 = 0_i64
    @buffer : Bytes = Bytes.new(INITIAL_BUFFER_BYTES)

    def initialize(@socket_identifier : Int32)
    end

    def send_text(text : String) : Bool
      LibGameShell.game_shell_relay_send(@socket_identifier, text.to_unsafe, text.bytesize) == 1
    end

    def list_of_received_texts : Array(String)
      list_of_texts = [] of String
      loop do
        received = LibGameShell.game_shell_relay_poll(@socket_identifier, @buffer.to_unsafe, @buffer.size)
        break if received == 0
        if received > 0
          list_of_texts << String.new(@buffer[0, received])
        elsif -received <= LibGameShell::RELAY_MAX_MESSAGE_BYTES
          @buffer = Bytes.new(-received)
        else
          drop_oldest_text(-received)
        end
      end
      list_of_texts
    end

    def status : RelaySocketStatus
      native = LibGameShell::RelayStatus.new
      LibGameShell.game_shell_relay_status(@socket_identifier, pointerof(native))
      RelaySocketStatus.new(RelaySocketState.from_value?(native.state) || RelaySocketState::Closed, native.close_code,
        native.error_code, native.negotiated_tls_version, native.last_pong_age_ms, native.pongs_received)
    end

    def ping : Nil
      LibGameShell.game_shell_relay_ping(@socket_identifier)
    end

    def close(close_code : Int32) : Nil
      LibGameShell.game_shell_relay_close(@socket_identifier, close_code)
    end

    # The shim never hands over a text above its limit, so this only guards a
    # shim that changed its limit: read the text once into a scratch buffer and drop it.
    private def drop_oldest_text(byte_count : Int32) : Nil
      scratch = Bytes.new(byte_count)
      LibGameShell.game_shell_relay_poll(@socket_identifier, scratch.to_unsafe, scratch.size)
      @texts_dropped_as_too_large += 1
    end
  end

  # Opens sockets in the shim and reads its wake count.
  class ShellRelaySocketOpener < RelaySocketOpener
    def open(url : String) : RelaySocket?
      socket_identifier = LibGameShell.game_shell_relay_open(url)
      socket_identifier == 0 ? nil : ShellRelaySocket.new(socket_identifier)
    end

    def wake_count : Int64
      counters.wakes
    end

    def counters : LibGameShell::RelayCounters
      native = LibGameShell::RelayCounters.new
      LibGameShell.game_shell_relay_counters(pointerof(native))
      native
    end
  end
end

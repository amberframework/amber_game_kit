module AmberGameKit::Mac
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

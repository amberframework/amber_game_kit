module AmberGameKit::Mac
  # Opens sockets in the shim and reads its wake count.
  #
  # A playtest against a relay on this machine (its TLS listener serving a
  # certificate from the kit's local authority, tooling/local_tls_relay.rb)
  # passes that authority as *trust_anchor_path*: every handshake then
  # trusts it and nothing else. `ReadRoomLaunchArguments` hands one over only
  # with `--playtest`; without it the system trust decides, as always.
  # Raises `RelayTrustAnchorRefused` when the file holds no certificate.
  class ShellRelaySocketOpener < RelaySocketOpener
    getter trust_anchor_path : Path?

    def initialize(@trust_anchor_path : Path? = nil)
      trust_anchor_path = @trust_anchor_path
      return unless trust_anchor_path
      if LibGameShell.game_shell_relay_trust_anchor(trust_anchor_path.to_s) != 1
        raise RelayTrustAnchorRefused.new("no DER or PEM certificate could be read from #{trust_anchor_path}")
      end
      Log.info { "relay sockets trust only the playtest authority in #{trust_anchor_path}" }
    end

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

    # Waits up to *timeout_ms* for every text handed to the shim to be
    # written (a final party copy in `will_quit`): true when none is left.
    def wait_for_sends(timeout_ms : Int32) : Bool
      LibGameShell.game_shell_relay_wait_for_sends(timeout_ms) == 1
    end
  end

  # A playtest named a relay trust anchor that holds no certificate.
  class RelayTrustAnchorRefused < AmberGameKit::Error
  end
end

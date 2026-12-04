module AmberGameKit::Mac
  # Where a relay socket stands, as the shim's `GameShellRelayState` says.
  enum RelaySocketState
    Closed     = 0
    Connecting = 1
    Open       = 2
    Closing    = 3
  end

  # One relay socket's state, read once per frame. `last_pong_age_ms` is -1
  # before the first pong; `negotiated_tls_version` is 0 until the task ends.
  record RelaySocketStatus, state : RelaySocketState, close_code : Int32, error_code : Int32,
    negotiated_tls_version : Int32, last_pong_age_ms : Int32, pongs_received : Int32

  # One WebSocket to the relay. `ShellRelaySocket` wraps the shim's C ABI;
  # `FakeRelaySocket` lets a spec script one. Every call is made on the main
  # thread, once per frame at most.
  module RelaySocket
    abstract def send_text(text : String) : Bool
    abstract def list_of_received_texts : Array(String) # drains everything queued since the last call
    abstract def status : RelaySocketStatus
    abstract def ping : Nil
    abstract def close(close_code : Int32) : Nil

    def open? : Bool
      status.state.open?
    end

    def closed? : Bool
      status.state.closed?
    end
  end

  # Opens relay sockets and counts system wakes.
  abstract class RelaySocketOpener
    abstract def open(url : String) : RelaySocket? # nil: refused URL or no free slot
    abstract def wake_count : Int64                # rises once per system wake
  end
end

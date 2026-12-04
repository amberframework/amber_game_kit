# Required first by `amber_game_kit/mac`: the socket's types come before the
# files (in name order) that include or subclass them.
require "./relay_socket_state"
require "./relay_socket_status"
require "./relay_socket_opener"

module AmberGameKit::Mac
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
end

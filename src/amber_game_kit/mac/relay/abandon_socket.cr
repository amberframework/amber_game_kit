module AmberGameKit::Mac
  # When the link replaces or lets go of a socket, then the socket is closed
  # with its reason's code and whatever it queued is thrown away unread, so a
  # `seat_moved` the relay sends to the old socket is never parsed. The link
  # drops its reference after this and never reads the socket again.
  struct AbandonSocket
    def initialize(@socket : RelaySocket, @abandon_reason : AbandonReason)
    end

    def perform : Nil
      @socket.list_of_received_texts
      @socket.close(@abandon_reason.value)
    end
  end
end

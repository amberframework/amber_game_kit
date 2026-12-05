module AmberGameKit::Relay
  # One phone's live connection to its room. A game's routes name it:
  # `websocket "/<game>/ws", AmberGameKit::Relay::GameSocket`.
  struct GameSocket < Amber::WebSockets::ClientSocket
    Log = ::Log.for(self)

    # Notes which listener the connection came in on and the visitor's
    # network; Amber closes the socket when the network holds its share.
    def on_connect : Bool
      registry = AmberGameKit::Relay.registry
      request = context.request
      registry.note_listener_route(socket, registry.listener_route_for(request.local_address))
      client_address = ResolveClientAddress.of_request(request, registry.client_address_rules, registry.list_of_cloudflare_address_ranges)
      registry.admit_connection(socket, client_address)
    end

    # Each text message, as a view of the connection's reused buffer. A game
    # message in the usual narrow form is passed on from these bytes without
    # allocating (`Registry#pass_on_game_message_frame`); any other is read
    # as an `Envelope`. Envelopes skip Amber's channel dispatch because the
    # relay routes by room code itself.
    def on_text_bytes(payload : Bytes) : Nil
      return unless admits_message?
      registry = AmberGameKit::Relay.registry
      return if registry.pass_on_game_message_frame(payload, socket)
      registry.handle(Envelope.from_json(String.new(payload)), socket)
    rescue ex : JSON::ParseException | JSON::SerializableError
      Log.debug { "ignored a message that was not an envelope: #{ex.message}" }
    end

    # Public so Amber's socket server can hand over a message as a String
    # (from a socket that is not one of Amber's connections).
    def on_message(message)
      return unless admits_message?
      AmberGameKit::Relay.registry.handle(Envelope.from_json(message.to_s), socket)
    rescue ex : JSON::ParseException | JSON::SerializableError
      Log.debug { "ignored a message that was not an envelope: #{ex.message}" }
    end

    # Spends one message from the socket's allowance; false when the message
    # is dropped, or when the socket kept sending past its limit and is closed.
    private def admits_message? : Bool
      return false if socket.closed?
      verdict = AmberGameKit::Relay.registry.judge_message_rate(socket)
      return false if verdict.dropped?
      if verdict.close_socket?
        Log.info { "closed a socket that kept sending past its message limit" }
        socket.close(HTTP::WebSocket::CloseCode::PolicyViolation, "too many messages")
        return false
      end
      true
    end

    def on_disconnect
      AmberGameKit::Relay.registry.release(socket)
    end
  end
end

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

    # Public so Amber's socket server can hand over each frame; envelopes skip
    # Amber's channel dispatch because the relay routes by room code itself.
    def on_message(message)
      return if socket.closed?
      registry = AmberGameKit::Relay.registry
      verdict = registry.judge_message_rate(socket)
      return if verdict.dropped?
      if verdict.close_socket?
        Log.info { "closed a socket that kept sending past its message limit" }
        socket.close(HTTP::WebSocket::CloseCode::PolicyViolation, "too many messages")
        return
      end
      registry.handle(Envelope.from_json(message.to_s), socket)
    rescue ex : JSON::ParseException | JSON::SerializableError
      Log.debug { "ignored a message that was not an envelope: #{ex.message}" }
    end

    def on_disconnect
      AmberGameKit::Relay.registry.release(socket)
    end
  end
end

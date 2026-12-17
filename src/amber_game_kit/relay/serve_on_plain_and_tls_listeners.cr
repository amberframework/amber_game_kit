module AmberGameKit::Relay
  # Serves the app on two listeners in one process: the plain
  # `server.host`:`server.port` listener (a loopback port in production,
  # behind Caddy's 443 route) and the TLS 1.3 listener from `tls_listener:`
  # (such as 0.0.0.0:2053, which Cloudflare reaches straight). One process owns every
  # room, so a guest on one route plays with a host on the other.
  #
  # `Amber::Server.start` binds one listener; this does what it does for one
  # process (checks the settings, applies the `server.gc_*` collector
  # settings, prepares the pipelines, traps Ctrl-C) and binds both through
  # Amber's own listener helpers.
  #
  # Both listeners run Amber's `DualProtocolServer` (`server.http2`). The TLS
  # listener offers ALPN `h2` and `http/1.1` only when it serves WebSockets
  # over HTTP/2 (`server.http2.enabled` and `server.http2.extended_connect`
  # both on), and then a phone's WebSocket runs as one stream of its HTTP/2
  # connection (RFC 8441); with either off it offers `http/1.1` alone, so
  # every client speaks HTTP/1.1 and opens WebSockets with an Upgrade. Each WebSocket reaches the
  # same route, `GameSocket` and registry over either protocol, and every
  # cap counts it once: the guard's per-visitor and listener limits and
  # `game_limits` count WebSockets (and requests in flight), so several
  # WebSocket streams on one HTTP/2 connection count one each, as the same
  # sockets over HTTP/1.1 would.
  #
  # Amber's `Server::BuildHTTPServer` builds the one server both listeners
  # bind, from the `server:` settings, so both are held to Amber's HTTP/1.1
  # limits as `Amber::Server.start` holds its one listener: the keep-alive,
  # head, body and write deadlines, `max_connections` across both listeners
  # together (past it new connections wait in the listen backlog), and
  # `listen_backlog`. A WebSocket, once upgraded, and an HTTP/2 connection
  # have no deadline from these settings. Each listener holds one connection
  # slot while it waits to accept, so the busier one serves at most
  # `max_connections - 1` at once, and a `max_connections` of 1 is refused
  # at bind. The guard sits in front of Amber's handler, so it runs first on
  # every request.
  #
  # Both listeners answer `<game base>warm_up` with 204 before Amber's
  # pipelines (`AnswerWarmUpRequest`), for exactly the base of each game
  # socket route drawn when it is built; relay_link.js fetches it on the TLS
  # origin before a link's first socket there.
  class ServeOnPlainAndTlsListeners
    Log = ::Log.for(self)

    class SettingsUnsupported < Error
    end

    getter amber_server : Amber::Server
    getter tls_listener : TlsListenerSettings
    getter http_server : Amber::HTTP2::DualProtocolServer
    # The plain listener; `server.host` and `server.port` unless given.
    getter plain_host : String
    getter plain_port : Int32

    # Told the TLS listener's port once it is bound, so it can tell which
    # listener each WebSocket came in on.
    getter registry : Registry
    # Bans, per-visitor limits and the access log for the TLS listener.
    getter guard : GuardTlsListener
    # Answers each served game's `<game base>warm_up`.
    getter answer_warm_up_request : AnswerWarmUpRequest

    def initialize(@amber_server : Amber::Server, @tls_listener : TlsListenerSettings, @registry : Registry = AmberGameKit::Relay.registry,
                   @plain_host : String = Amber.settings.host, @plain_port : Int32 = Amber.settings.port)
      @answer_warm_up_request = AnswerWarmUpRequest.for_game_socket_routes(@amber_server.router)
      @guard = GuardTlsListener.from_settings(@tls_listener, @registry, @answer_warm_up_request)
      handler = HTTP::Server.build_middleware([@guard, @answer_warm_up_request, @amber_server.handler] of HTTP::Handler)
      @http_server = Amber::Server::BuildHTTPServer.new(handler, Amber.settings.server).perform
    end

    def perform : Nil
      plain_address, tls_address = bind_both_listeners
      Log.info { "serving on http://#{plain_address} and https://#{tls_address} (TLS 1.3)" }
      Signal::INT.trap do
        Signal::INT.reset
        Log.info { "shutting down" }
        http_server.close
      end
      http_server.listen
    end

    # Binds both listeners and returns their addresses, plain first. Ports
    # of 0 take any free port, as the specs do.
    def bind_both_listeners : {Socket::IPAddress, Socket::IPAddress}
      check_settings!
      settings = Amber.settings
      Amber::Server::ApplyCollectorSettings.new(settings.server).perform
      amber_server.handler.prepare_pipelines
      plain_address = Amber::Server.bind_tcp_listener(http_server, plain_host, plain_port,
        settings.port_reuse, settings.server.tcp_nodelay?, settings.server.listen_backlog)
      tls_address = Amber::TLS::Backend.bind_listener(http_server, tls_listener.host, tls_listener.port,
        tls_listener.key_file, tls_listener.cert_file, settings.port_reuse, settings.server.tcp_nodelay?,
        list_of_alpn_protocols: list_of_tls_alpn_protocols, listen_backlog: settings.server.listen_backlog)
      registry.tls_listener_port = tls_address.port
      {plain_address, tls_address}
    end

    # The ALPN protocols the TLS listener offers: `h2` first only while it
    # serves WebSockets over HTTP/2, else `http/1.1` alone.
    def list_of_tls_alpn_protocols : Array(String)
      http2 = Amber.settings.server.http2
      serves_websockets_over_http2 = http2.enabled? && http2.allows_extended_connect?
      serves_websockets_over_http2 ? Amber::TLS::LIST_OF_ALPN_PROTOCOLS : Amber::TLS::LIST_OF_HTTP1_ALPN_PROTOCOLS
    end

    # Raises `SettingsUnsupported` for settings this layout cannot serve: a
    # second process, a UNIX socket, `server.ssl` (the plain listener stays
    # plain) or both listeners on one port; and `SettingsRefused` for a TLS
    # listener cap that leaves the plain listener no slot
    # (`TlsListenerSettings#check_plain_listener_keeps_a_slot!`).
    private def check_settings! : Nil
      settings = Amber.settings
      amber_server.check_listener_settings!
      tls_listener.check_plain_listener_keeps_a_slot!(settings.server.max_connections)
      raise SettingsUnsupported.new("tls_listener serves one process; set process_count to 1") if settings.process_count > 1
      raise SettingsUnsupported.new("tls_listener cannot be combined with server.unix_socket") if settings.server.listens_on_unix_socket?
      raise SettingsUnsupported.new("tls_listener keeps the server.host listener plain; leave server.ssl unset") if amber_server.ssl_enabled?
      if plain_port == tls_listener.port && tls_listener.port != 0
        raise SettingsUnsupported.new("tls_listener.port must differ from server.port (#{plain_port})")
      end
    end
  end
end

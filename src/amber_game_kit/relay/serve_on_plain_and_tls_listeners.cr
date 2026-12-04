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
  class ServeOnPlainAndTlsListeners
    Log = ::Log.for(self)

    class SettingsUnsupported < Error
    end

    getter amber_server : Amber::Server
    getter tls_listener : TlsListenerSettings
    getter http_server : HTTP::Server
    # The plain listener; `server.host` and `server.port` unless given.
    getter plain_host : String
    getter plain_port : Int32

    # Told the TLS listener's port once it is bound, so it can tell which
    # listener each WebSocket came in on.
    getter registry : Registry
    # Bans, per-visitor limits and the access log for the TLS listener.
    getter guard : GuardTlsListener

    def initialize(@amber_server : Amber::Server, @tls_listener : TlsListenerSettings, @registry : Registry = AmberGameKit::Relay.registry,
                   @plain_host : String = Amber.settings.host, @plain_port : Int32 = Amber.settings.port)
      @guard = GuardTlsListener.from_settings(@tls_listener, @registry)
      @http_server = HTTP::Server.new([@guard, @amber_server.handler] of HTTP::Handler)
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
        settings.port_reuse, settings.server.tcp_nodelay?)
      # The listener is a plain HTTP::Server, which speaks HTTP/1.1 only, so
      # ALPN offers http/1.1 alone; Amber's default list offers h2 first, and
      # a client that took it (every browser, curl) would get HTTP/1.1 bytes.
      tls_address = Amber::TLS::Backend.bind_listener(http_server, tls_listener.host, tls_listener.port,
        tls_listener.key_file, tls_listener.cert_file, settings.port_reuse, settings.server.tcp_nodelay?,
        list_of_alpn_protocols: Amber::TLS::LIST_OF_HTTP1_ALPN_PROTOCOLS)
      registry.tls_listener_port = tls_address.port
      {plain_address, tls_address}
    end

    # Raises `SettingsUnsupported` for settings this layout cannot serve: a
    # second process, a UNIX socket, `server.ssl` (the plain listener stays
    # plain) or both listeners on one port.
    private def check_settings! : Nil
      settings = Amber.settings
      amber_server.check_listener_settings!
      raise SettingsUnsupported.new("tls_listener serves one process; set process_count to 1") if settings.process_count > 1
      raise SettingsUnsupported.new("tls_listener cannot be combined with server.unix_socket") if settings.server.listens_on_unix_socket?
      raise SettingsUnsupported.new("tls_listener keeps the server.host listener plain; leave server.ssl unset") if amber_server.ssl_enabled?
      if plain_port == tls_listener.port && tls_listener.port != 0
        raise SettingsUnsupported.new("tls_listener.port must differ from server.port (#{plain_port})")
      end
    end
  end
end

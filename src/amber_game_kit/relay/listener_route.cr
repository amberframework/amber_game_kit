module AmberGameKit::Relay
  # Which of the relay's two listeners a screen's WebSocket came in on.
  enum ListenerRoute
    # The relay's own TLS 1.3 listener (such as 2053 or 8443 in production), which
    # Cloudflare reaches with no Caddy in between.
    TlsListener
    # The plain loopback listener behind Caddy's 443 route.
    ProxiedRoute

    # The route of a connection that arrived at *local_address*, given the
    # port the TLS listener is on (0 when it is off). A connection whose
    # address is unknown counts as proxied, the dearer route.
    def self.for_local_address(local_address : Socket::Address?, tls_listener_port : Int32) : self
      if local_address.is_a?(Socket::IPAddress) && tls_listener_port > 0 && local_address.port == tls_listener_port
        TlsListener
      else
        ProxiedRoute
      end
    end
  end
end

module AmberGameKit::Relay
  # The relay's second listener: TLS 1.3 on Beryl, which Cloudflare reaches
  # straight on one of its proxied HTTPS ports, beside the plain `server.host`:`server.port`
  # listener that Caddy's 443 route proxies to. Both listeners serve one app
  # in one process, so every room lives in one registry whichever way a
  # screen came in.
  #
  # The defaults are here and leave the listener off; a `tls_listener:`
  # section in config/environments/<env>.yml turns it on, and so does
  # `AMBER_TLS_LISTENER_<FIELD>` in the environment. The guard settings
  # (`GuardTlsListener`) apply to the TLS listener only; Caddy guards 443.
  struct TlsListenerSettings
    include YAML::Serializable

    DEFAULT_ACCESS_LOG_LOGGER_NAME = "relay.tls"

    getter host : String = "0.0.0.0"
    # 0 leaves the listener off.
    getter port : Int32 = 0
    # PEM files. In production systemd hands the service its own copy of the
    # Cloudflare Origin key and certificate (`LoadCredential=` in
    # deploy/<game>-relay.service), so Caddy's files keep their owner and mode.
    getter key_file : String = ""
    getter cert_file : String = ""
    # JSON access log, one line per request and per refusal; empty writes none.
    getter access_log_file : String = ""
    # The `logger` field of each access log line; a game names its own, such as "quest.tls".
    getter access_log_logger_name : String = DEFAULT_ACCESS_LOG_LOGGER_NAME
    # Cloudflare's edge ranges, whose `Cf-Connecting-Ip` is trusted; empty
    # trusts no peer, so every visitor is its peer address.
    getter cloudflare_ranges_file : String = ""
    # The fail2ban block list (the Caddy snippet); empty bans nobody.
    getter blocklist_file : String = ""
    # Open connections (requests in flight and live WebSockets) one visitor
    # address may hold.
    getter max_connections_per_visitor : Int32 = 24
    # New connections (requests; a WebSocket open is one) one visitor
    # address may make in a minute.
    getter new_connections_per_visitor_per_minute : Int32 = 90
    # Open connections the TLS listener holds in all.
    getter max_open_connections : Int32 = 320

    def initialize(@host = "0.0.0.0", @port = 0, @key_file = "", @cert_file = "", @access_log_file = "", @access_log_logger_name = DEFAULT_ACCESS_LOG_LOGGER_NAME,
                   @cloudflare_ranges_file = "", @blocklist_file = "", @max_connections_per_visitor = 24,
                   @new_connections_per_visitor_per_minute = 90, @max_open_connections = 320)
    end

    # True when a port, a key and a certificate are all set.
    def enabled? : Bool
      port > 0 && !key_file.empty? && !cert_file.empty?
    end
  end
end

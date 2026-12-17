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
    # Open connections the TLS listener holds in all. Under a capped
    # `server.max_connections` it stays at least 2 below that cap
    # (`check_plain_listener_keeps_a_slot!`).
    getter max_open_connections : Int32 = 320

    def initialize(@host = "0.0.0.0", @port = 0, @key_file = "", @cert_file = "", @access_log_file = "", @access_log_logger_name = DEFAULT_ACCESS_LOG_LOGGER_NAME,
                   @cloudflare_ranges_file = "", @blocklist_file = "", @max_connections_per_visitor = 24,
                   @new_connections_per_visitor_per_minute = 90, @max_open_connections = 320)
    end

    # True when a port, a key and a certificate are all set.
    def enabled? : Bool
      port > 0 && !key_file.empty? && !cert_file.empty?
    end

    # Raises `SettingsRefused` unless `max_open_connections` is at least 1
    # and, under a capped *max_connections* (`server.max_connections`, the
    # slot pool both listeners share), at most *max_connections* - 2.
    #
    # Each listener holds one slot while it waits to accept. A full TLS
    # listener needs its own slot to accept, and turn away, one more
    # connection ("listener full"), and the plain listener needs one to
    # answer the 443 route and `/<game>/health`. With a higher cap a full
    # TLS crowd takes every slot, and the plain listener's requests wait in
    # the listen backlog with no answer and no error (kit#41).
    #
    # A *max_connections* of 0 (no cap) needs no room. One of 1 is left to
    # Amber, which refuses fewer slots than listeners when they bind.
    def check_plain_listener_keeps_a_slot!(max_connections : Int32) : Nil
      unless max_open_connections >= 1
        raise SettingsRefused.new("tls_listener.max_open_connections must be at least 1, got #{max_open_connections}")
      end
      return if max_connections < 2
      largest_allowed = max_connections - 2
      return if max_open_connections <= largest_allowed
      raise SettingsRefused.new("tls_listener.max_open_connections is #{max_open_connections}, above #{largest_allowed}: " \
                                "it must leave 2 of server.max_connections (#{max_connections}) to the TLS listener's own wait " \
                                "and the plain listener, so the plain listener still answers when the TLS listener is full")
    end
  end
end

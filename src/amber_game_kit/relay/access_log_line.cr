module AmberGameKit::Relay
  # One line of the TLS listener's access log, shaped like Caddy's JSON
  # access log so the agentc-caddy-* fail2ban filters read it unchanged:
  # `ts` in Unix seconds, `client_ip` (the visitor) before `uri`, and
  # `status` followed by more fields. `event` is `request` for a served
  # request (a WebSocket open is one, status 101) and `refused` for one the
  # listener turned away, with the reason.
  struct AccessLogLine
    include JSON::Serializable

    getter ts : Float64
    getter logger : String
    getter client_ip : String
    getter peer_ip : String
    getter method : String
    getter host : String
    getter uri : String
    getter proto : String
    getter event : String
    getter status : Int32
    getter reason : String
    getter duration_ms : Float64

    def initialize(@ts, @logger, @client_ip, @peer_ip, @method, @host, @uri, @proto, @event, @status, @reason = "", @duration_ms = 0.0)
    end
  end
end

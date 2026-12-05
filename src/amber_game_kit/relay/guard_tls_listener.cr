module AmberGameKit::Relay
  # The TLS listener's front door, run before Amber's pipelines for every
  # request that arrived on the TLS listener's port (requests from Caddy's
  # 443 route pass straight through; Caddy guards them). It:
  #
  # - takes the visitor's address from `Cf-Connecting-Ip` when the peer is a
  #   Cloudflare edge address (`VisitorAddress`), else the peer address;
  # - answers a visitor fail2ban has banned with 403 (`VisitorBlocklist`);
  # - turns away a visitor past its open or new-connection limits, or any
  #   visitor while the listener is full, with 429 (`VisitorConnectionLedger`);
  # - writes one access log line per request and per refusal (`AccessLogLine`),
  #   which the game's TLS fail2ban jails read.
  #
  # A warm-up request (`AnswerWarmUpRequest`) counts like any other: one of
  # the visitor's new connections per minute, opened and closed at once, so
  # a flood of them draws logged 429 refusals the fail2ban jails act on. It
  # skips only the per-request success line (one per page load would be
  # noise).
  class GuardTlsListener
    include HTTP::Handler
    Log = ::Log.for(self)

    getter registry : Registry
    getter visitor_address : VisitorAddress
    getter blocklist : VisitorBlocklist
    getter ledger : VisitorConnectionLedger
    getter access_log : IO?
    # The `logger` field of each access log line, such as "quest.tls".
    getter access_log_logger_name : String
    # Tells a warm-up request from the rest.
    getter answer_warm_up_request : AnswerWarmUpRequest

    def initialize(@registry : Registry, @visitor_address : VisitorAddress, @blocklist : VisitorBlocklist,
                   @ledger : VisitorConnectionLedger, @access_log : IO? = nil,
                   @access_log_logger_name : String = TlsListenerSettings::DEFAULT_ACCESS_LOG_LOGGER_NAME,
                   @answer_warm_up_request : AnswerWarmUpRequest = AnswerWarmUpRequest.new(Set(String).new))
    end

    # Builds the guard from the `tls_listener:` settings; the access log is
    # opened for appending (systemd's LogsDirectory= makes its folder).
    def self.from_settings(settings : TlsListenerSettings, registry : Registry,
                           answer_warm_up_request : AnswerWarmUpRequest = AnswerWarmUpRequest.new(Set(String).new)) : self
      access_log = settings.access_log_file.empty? ? nil : File.open(settings.access_log_file, "a")
      access_log.try(&.sync = true)
      new(registry, VisitorAddress.from_file(settings.cloudflare_ranges_file), VisitorBlocklist.new(settings.blocklist_file),
        VisitorConnectionLedger.new(settings.max_connections_per_visitor, settings.new_connections_per_visitor_per_minute,
          settings.max_open_connections), access_log, settings.access_log_logger_name, answer_warm_up_request)
    end

    def call(context : HTTP::Server::Context) : Nil
      return call_next(context) unless registry.listener_route_for(context.request.local_address).tls_listener?
      started_at = Time.instant
      peer = peer_address_of(context)
      visitor = visitor_address.visitor_for(peer, context.request.headers[VisitorAddress::HEADER]?)
      if blocklist.banned?(visitor)
        refuse(context, visitor, peer, 403, "banned")
        return
      end
      verdict = ledger.open(visitor)
      unless verdict.admitted?
        refuse(context, visitor, peer, 429, verdict.to_s.underscore)
        return
      end
      if answer_warm_up_request.warm_up_request?(context.request)
        ledger.close(visitor)
        call_next(context)
        return
      end
      is_upgraded = false
      begin
        call_next(context)
        if upgrade = context.response.upgrade_handler
          is_upgraded = true
          context.response.upgrade_handler = ->(io : IO) do
            begin
              upgrade.call(io)
            ensure
              ledger.close(visitor)
            end
          end
        end
      ensure
        ledger.close(visitor) unless is_upgraded
        write_line(context, visitor, peer, "request", context.response.status_code, "", started_at)
      end
    end

    private def refuse(context : HTTP::Server::Context, visitor : String, peer : String, status : Int32, reason : String) : Nil
      response = context.response
      response.status_code = status
      response.headers["Connection"] = "close"
      if status == 403
        response.headers["X-AgentC-Blocked"] = "fail2ban"
        response.print("Forbidden")
      else
        response.headers["Retry-After"] = "10"
        response.print("Too Many Requests")
      end
      write_line(context, visitor, peer, "refused", status, reason, Time.instant)
      Log.info { "TLS listener refused #{visitor} (#{reason})" }
    end

    private def write_line(context : HTTP::Server::Context, visitor : String, peer : String, event : String, status : Int32,
                           reason : String, started_at : Time::Instant) : Nil
      access_log = @access_log
      return unless access_log
      request = context.request
      line = AccessLogLine.new(Time.utc.to_unix_ms / 1000.0, access_log_logger_name, visitor, peer, request.method, request.headers["Host"]? || "",
        request.resource, request.version, event, status, reason, ((Time.instant - started_at).total_milliseconds).round(1))
      access_log.puts(line.to_json)
    rescue ex : IO::Error
      Log.warn { "TLS access log write failed: #{ex.message}" }
    end

    private def peer_address_of(context : HTTP::Server::Context) : String
      remote = context.request.remote_address
      remote.is_a?(Socket::IPAddress) ? remote.address : ""
    end
  end
end

module AmberGameKit::Relay
  # The one-line health text the deploy check and the playtest read: the
  # room and game counts against the cap, how guests and TVs reach their hosts,
  # which listener every phone and TV came in on, how much of the CPU budget the
  # running games use, and how long direct links took to open per path.
  #
  # Given *seen_as* (the address the relay resolved for the health request),
  # the line ends with ", seen as ADDRESS", so a check after a deploy proves
  # the 443 route passes the visitor's address through the game's proxy
  # header (kit issue #11 item 5). A game's health controller passes it with
  # `HealthSummary.of_request`.
  struct HealthSummary
    def initialize(@registry : Registry, @game_name : String, @seen_as : String? = nil)
    end

    # The summary for a health *request*: its visitor address resolved by the
    # registry's client address rules, as the per-network limits see it.
    def self.of_request(registry : Registry, game_name : String, request : HTTP::Request) : HealthSummary
      seen_as = ResolveClientAddress.of_request(request, registry.client_address_rules, registry.list_of_cloudflare_address_ranges)
      new(registry, game_name, seen_as)
    end

    def text : String
      count_by_path = @registry.screen_count_by_connection_path
      count_by_route = @registry.screen_count_by_listener_route
      tls_listener_port = @registry.tls_listener_port
      tls_listener_name = tls_listener_port > 0 ? "the #{tls_listener_port} TLS listener" : "the TLS listener (off)"
      budget_percent = (@registry.game_cost_budget_used * 100).round(1)
      relay_only_percent = (@registry.relay_only_screen_share * 100).round(1)
      line = "#{@game_name} relay ok, #{@registry.room_count} rooms open, " \
             "#{@registry.active_game_count} games active of #{@registry.game_limits.max_active_games} allowed, " \
             "screens connected directly #{count_by_path[ConnectionPath::Direct]}, " \
             "through TURN #{count_by_path[ConnectionPath::Turn]}, " \
             "through the relay only #{count_by_path[ConnectionPath::RelayOnly]}, " \
             "screens on #{tls_listener_name} #{count_by_route[ListenerRoute::TlsListener]}, " \
             "through the 443 route #{count_by_route[ListenerRoute::ProxiedRoute]}, " \
             "game cost budget used #{budget_percent}% at #{relay_only_percent}% relay-only screens, " \
             "time to open: #{@registry.open_time_text}"
      seen_as = @seen_as
      seen_as ? "#{line}, seen as #{seen_as}" : line
    end
  end
end

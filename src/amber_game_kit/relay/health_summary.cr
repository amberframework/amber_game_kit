module AmberGameKit::Relay
  # The one-line health text the deploy check and the playtest read: the
  # room and game counts against the cap, how guests and TVs reach their hosts,
  # which listener every phone and TV came in on, how much of the CPU budget the
  # running games use, and how long direct links took to open per path.
  struct HealthSummary
    def initialize(@registry : Registry, @game_name : String)
    end

    def text : String
      count_by_path = @registry.screen_count_by_connection_path
      count_by_route = @registry.screen_count_by_listener_route
      tls_listener_port = @registry.tls_listener_port
      tls_listener_name = tls_listener_port > 0 ? "the #{tls_listener_port} TLS listener" : "the TLS listener (off)"
      budget_percent = (@registry.game_cost_budget_used * 100).round(1)
      relay_only_percent = (@registry.relay_only_screen_share * 100).round(1)
      "#{@game_name} relay ok, #{@registry.room_count} rooms open, " \
      "#{@registry.active_game_count} games active of #{@registry.game_limits.max_active_games} allowed, " \
      "screens connected directly #{count_by_path[ConnectionPath::Direct]}, " \
      "through TURN #{count_by_path[ConnectionPath::Turn]}, " \
      "through the relay only #{count_by_path[ConnectionPath::RelayOnly]}, " \
      "screens on #{tls_listener_name} #{count_by_route[ListenerRoute::TlsListener]}, " \
      "through the 443 route #{count_by_route[ListenerRoute::ProxiedRoute]}, " \
      "game cost budget used #{budget_percent}% at #{relay_only_percent}% relay-only screens, " \
      "time to open: #{@registry.open_time_text}"
    end
  end
end

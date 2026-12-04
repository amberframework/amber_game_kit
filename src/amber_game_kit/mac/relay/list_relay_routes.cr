module AmberGameKit::Mac
  # When the link connects, then these are the routes it tries, best first:
  # the TLS listener's route when the game runs one, then the page's route.
  # A forced URL (`--relay-url`) is the only route.
  struct ListRelayRoutes
    def initialize(@relay_settings : RelaySettings, @forced_url : String? = nil)
    end

    def perform : Array(RelayRoute)
      if forced_url = @forced_url
        return [RelayRoute.new("page", forced_url)]
      end
      list_of_routes = [] of RelayRoute
      if tls_port = @relay_settings.tls_port
        list_of_routes << RelayRoute.new("tls", "wss://#{@relay_settings.host}:#{tls_port}#{@relay_settings.base_path}ws")
      end
      list_of_routes << RelayRoute.new("page", "wss://#{@relay_settings.host}#{@relay_settings.base_path}ws")
      list_of_routes
    end
  end
end

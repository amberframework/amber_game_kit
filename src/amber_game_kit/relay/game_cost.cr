module AmberGameKit::Relay
  # What one running game costs the relay's CPU budget, from games measured
  # at that budget.
  #
  # Each list holds the games one relay carried at the budget (relay plus its
  # proxy at 3.9% of one M4 core, the production share; see production.yml)
  # for the matching share of guest and TV screens that stay relay-only. The
  # measured game had `screens_per_measured_game` screens (a host, three
  # guests and a TV). Each room is priced from its own screens: every screen
  # costs `1 / (games_carried(its route, the room's relay-only share) x
  # screens_per_measured_game)`, so a measured-shape room on the TLS listener
  # costs `1 / games_on_tls_listener` and an 8-screen room 8/5 of that. A room
  # with fewer screens keeps a whole measured game's reservation, because a
  # guest may always join a running game. The figures are interpolated
  # between the measured shares and held flat past the ends. New games start
  # only while the costs add up to at most the whole budget (1.0), each
  # priced at the p2p-off worst case on its starter's route.
  #
  # The defaults are the measured figures; a `game_cost:` section in
  # config/environments/<env>.yml overrides them.
  struct GameCost
    include YAML::Serializable

    class FiguresInvalid < Error
    end

    # The kit's defaults are Quest's GR1 quest-beryl (2026-11-28) step tables, read at
    # 3.93% of one M4 core with capacity-final's interpolation (tables.rb),
    # each rounded down to a whole game. The 443 route with p2p off is the
    # most games at or under 3.93% in every run that measured it: 9 (the
    # first run had 4.0% at 10 games; three later runs crossed at 10.8 to 11.2).
    DEFAULT_RELAY_ONLY_SHARES     = [0.10, 0.25, 0.50, 1.0]
    DEFAULT_GAMES_ON_TLS_LISTENER = [52.0, 29.0, 26.0, 22.0]
    DEFAULT_GAMES_THROUGH_PROXY   = [28.0, 15.0, 11.0, 9.0]
    # The load generator's game: a host, three guest phones and one TV.
    DEFAULT_SCREENS_PER_MEASURED_GAME = 5

    # Shares of guest and TV screens that stay relay-only, ascending; p2p
    # off is 1.0.
    getter list_of_relay_only_shares : Array(Float64) = DEFAULT_RELAY_ONLY_SHARES.dup
    getter list_of_games_on_tls_listener : Array(Float64) = DEFAULT_GAMES_ON_TLS_LISTENER.dup
    getter list_of_games_through_proxy : Array(Float64) = DEFAULT_GAMES_THROUGH_PROXY.dup
    getter screens_per_measured_game : Int32 = DEFAULT_SCREENS_PER_MEASURED_GAME

    def initialize(@list_of_relay_only_shares = DEFAULT_RELAY_ONLY_SHARES.dup,
                   @list_of_games_on_tls_listener = DEFAULT_GAMES_ON_TLS_LISTENER.dup,
                   @list_of_games_through_proxy = DEFAULT_GAMES_THROUGH_PROXY.dup,
                   @screens_per_measured_game = DEFAULT_SCREENS_PER_MEASURED_GAME)
    end

    # Raises `FiguresInvalid` unless the three lists line up: the same
    # length, at least one point, shares ascending, every game count above 0
    # and a measured game of at least one screen.
    def check_figures! : self
      count = list_of_relay_only_shares.size
      raise FiguresInvalid.new("game_cost needs at least one measured share") if count.zero?
      unless list_of_games_on_tls_listener.size == count && list_of_games_through_proxy.size == count
        raise FiguresInvalid.new("game_cost lists must have one game count per share (#{count})")
      end
      unless list_of_relay_only_shares.each_cons_pair.all? { |lower, higher| lower < higher }
        raise FiguresInvalid.new("game_cost shares must ascend")
      end
      raise FiguresInvalid.new("game_cost screens_per_measured_game must be above 0") unless screens_per_measured_game.positive?
      unless (list_of_games_on_tls_listener + list_of_games_through_proxy).all?(&.positive?)
        raise FiguresInvalid.new("game_cost game counts must be above 0")
      end
      self
    end

    # Games one relay carries on *route* when *relay_only_share* of the
    # screens stay relay-only.
    def games_carried(route : ListenerRoute, relay_only_share : Float64) : Float64
      list_of_games = route.tls_listener? ? list_of_games_on_tls_listener : list_of_games_through_proxy
      interpolate(list_of_games, relay_only_share)
    end

    # The budget share of one room whose screens came in on *list_of_routes*
    # (every seated phone and TV, host included), when *relay_only_share* of
    # its own guests and TVs stay relay-only.
    def cost_of_room(list_of_routes : Array(ListenerRoute), relay_only_share : Float64) : Float64
      return 0.0 if list_of_routes.empty?
      list_of_screen_costs = list_of_routes.map { |route| 1.0 / (games_carried(route, relay_only_share) * screens_per_measured_game) }
      screen_count = list_of_routes.size
      # Seats still empty in a measured-shape game are held at the room's mean screen.
      list_of_screen_costs.sum * {screen_count, screens_per_measured_game}.max / screen_count
    end

    # What a game about to start on *route* is priced at: a measured-shape
    # game with p2p off, until its screens report their paths.
    def cost_of_new_game(route : ListenerRoute) : Float64
      cost_of_room([route], list_of_relay_only_shares.last)
    end

    private def interpolate(list_of_games : Array(Float64), share : Float64) : Float64
      shares = list_of_relay_only_shares
      return list_of_games.first if share <= shares.first
      return list_of_games.last if share >= shares.last
      upper = shares.index { |measured| measured >= share } || shares.size - 1
      lower = upper - 1
      fraction = (share - shares[lower]) / (shares[upper] - shares[lower])
      list_of_games[lower] + (list_of_games[upper] - list_of_games[lower]) * fraction
    end
  end
end

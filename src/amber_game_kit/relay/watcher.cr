module AmberGameKit::Relay
  # One screen watching a room without a seat: a TV showing the game. The
  # relay names it (`Registry::WATCHER_ID_PREFIX` and random hex), feeds it
  # worlds and positions as it feeds a guest, and lets it trade
  # `direct_link_signal` messages with the host. A watcher never counts as a
  # player: it holds no seat, keeps no room open, never takes the host role
  # and sends no game kinds. It keeps the state every screen keeps
  # (`Screen`). Lives only in memory.
  class Watcher
    include Screen

    getter watcher_identifier : String
    getter watched_at : Time::Instant

    def initialize(@watcher_identifier : String, @socket : HTTP::WebSocket, @watched_at : Time::Instant)
      @credentials_minted_at = @watched_at
    end
  end
end

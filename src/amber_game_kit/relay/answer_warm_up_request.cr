module AmberGameKit::Relay
  # The route relay_link.js fetches on the TLS origin before a link's first
  # socket there (`GET <game base>warm_up`), so the browser already holds a
  # connection to that origin for the WebSocket to use (an HTTP/2 one where
  # the listener offers h2). It answers 204 with no body and does no work:
  # no room, registry lock or allocation beyond the response, and it never
  # reaches Amber's pipelines or their logger. Over HTTP/1.1 the server
  # closes the connection after the 204 (see `#call`).
  #
  # A game's base is where its socket route is mounted: relay_link.js opens
  # `<base>ws`, so `websocket "/quest/ws", GameSocket` serves the game at
  # `/quest/` and its warm-up is `/quest/warm_up`. Only those exact paths are
  # warm-ups; any other path, `/quest/rooms/:code/warm_up` included, goes on
  # to the game's routes.
  #
  # `ServeOnPlainAndTlsListeners` puts it after `GuardTlsListener` and before
  # the game's Amber handler, so every game served on both listeners has the
  # route. On the TLS listener the guard refuses a banned visitor and counts
  # a warm-up against the visitor's new connections per minute.
  class AnswerWarmUpRequest
    include HTTP::Handler

    # The end of every game's socket route; relay_link.js opens `<base>ws`.
    SOCKET_PATH_ENDING  = "/ws"
    WARM_UP_PATH_ENDING = "warm_up"

    # The exact warm-up paths, one per game served.
    getter collection_of_warm_up_paths : Set(String)

    def initialize(@collection_of_warm_up_paths : Set(String))
    end

    # One warm-up path for each socket route of *router* that ends in `/ws`,
    # the way a game's `websocket "/<game>/ws", GameSocket` does. The game's
    # routes are drawn before the relay starts serving.
    def self.for_game_socket_routes(router : Amber::Router::Router = Amber::Server.router) : self
      collection_of_warm_up_paths = Set(String).new
      router.socket_routes.each do |socket_route|
        socket_path = socket_route[:path]
        next unless socket_path.ends_with?(SOCKET_PATH_ENDING)
        collection_of_warm_up_paths << warm_up_path_for_socket_path(socket_path)
      end
      new(collection_of_warm_up_paths)
    end

    # `/quest/ws` gives `/quest/warm_up`.
    def self.warm_up_path_for_socket_path(socket_path : String) : String
      socket_path.rchop("ws") + WARM_UP_PATH_ENDING
    end

    # True for a GET or HEAD of exactly one of the games' warm-up paths.
    def warm_up_request?(request : HTTP::Request) : Bool
      (request.method == "GET" || request.method == "HEAD") && collection_of_warm_up_paths.includes?(request.path)
    end

    # Answers a warm-up with 204 and `Connection: close`. Over HTTP/1.1 the
    # server then closes the socket: Chrome runs an HTTP/1.1 WebSocket on a
    # connection of its own, so an idle keep-alive connection left by the
    # warm-up would cost the relay memory (about 57 KiB each, kit#20
    # review 3) and buy nothing. Over HTTP/2 Amber drops the hop-by-hop
    # header, and the connection stays open for the WebSocket's extended
    # CONNECT, which is what the warm-up is for.
    def call(context : HTTP::Server::Context) : Nil
      return call_next(context) unless warm_up_request?(context.request)
      response = context.response
      response.headers["Connection"] = "close"
      response.status_code = 204
    end
  end
end

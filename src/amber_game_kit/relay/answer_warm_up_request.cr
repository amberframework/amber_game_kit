module AmberGameKit::Relay
  # The route relay_link.js fetches on the TLS origin before a link's first
  # socket there (`GET <game base>warm_up`), so the browser already holds a
  # connection to that origin for the WebSocket to use (an HTTP/2 one where
  # the listener offers h2). It answers 204 with no body and does no work:
  # no room, registry lock or allocation beyond the response, and it never
  # reaches Amber's pipelines or their logger. Over HTTP/1.1 the server
  # closes the connection after the 204 (see `#call`).
  #
  # `ServeOnPlainAndTlsListeners` puts it after `GuardTlsListener` and before
  # the game's Amber handler, so every game served on both listeners has the
  # route under any base path. On the TLS listener the guard still refuses a
  # banned visitor, but lets a warm-up through without counting it against
  # the visitor's connection limits or writing an access log line.
  class AnswerWarmUpRequest
    include HTTP::Handler

    PATH_ENDING = "/warm_up"

    # True for a GET or HEAD of a path ending in `/warm_up`.
    def self.warm_up_request?(request : HTTP::Request) : Bool
      (request.method == "GET" || request.method == "HEAD") && request.path.ends_with?(PATH_ENDING)
    end

    # Answers a warm-up with 204 and `Connection: close`. Over HTTP/1.1 the
    # server then closes the socket: Chrome runs an HTTP/1.1 WebSocket on a
    # connection of its own, so an idle keep-alive connection left by the
    # warm-up would cost the relay memory (about 57 KiB each, kit#20
    # review 3) and buy nothing. Over HTTP/2 Amber drops the hop-by-hop
    # header, and the connection stays open for the WebSocket's extended
    # CONNECT, which is what the warm-up is for.
    def call(context : HTTP::Server::Context) : Nil
      return call_next(context) unless self.class.warm_up_request?(context.request)
      response = context.response
      response.headers["Connection"] = "close"
      response.status_code = 204
    end
  end
end

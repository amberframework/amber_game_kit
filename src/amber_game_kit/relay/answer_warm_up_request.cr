module AmberGameKit::Relay
  # The route relay_link.js fetches on the TLS origin before a link's first
  # socket there (`GET <game base>warm_up`), so the browser already holds a
  # connection to that origin for the WebSocket to use (an HTTP/2 one where
  # the listener offers h2). It answers 204 with no body and does no work:
  # no room, registry lock or allocation beyond the response, and it never
  # reaches Amber's pipelines or their logger.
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

    def call(context : HTTP::Server::Context) : Nil
      return call_next(context) unless self.class.warm_up_request?(context.request)
      context.response.status_code = 204
    end
  end
end

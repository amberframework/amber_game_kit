require_relative "spec_helper"
require_relative "../web_socket_transport_check"

# The net log reading of web_socket_transport_check.rb, on small hand-made
# logs shaped as Chrome 158 writes them (--log-net-log): numeric event types
# named in constants.logEventTypes, header lines as "name: value".
describe AmberGameKit::Tooling::ReadWebSocketTransportsFromNetLog do
  EVENT_TYPE_BY_NAME = {
    "HTTP2_SESSION_SEND_HEADERS" => 1, "HTTP2_SESSION_RECV_HEADERS" => 2,
    "HTTP_TRANSACTION_SEND_REQUEST_HEADERS" => 3, "HTTP_TRANSACTION_READ_RESPONSE_HEADERS" => 4,
    "HTTP_TRANSACTION_HTTP2_SEND_REQUEST_HEADERS" => 5,
  }.freeze

  def event(name, source_id, params)
    { "time" => "1", "type" => EVENT_TYPE_BY_NAME.fetch(name), "source" => { "id" => source_id, "type" => 1 }, "phase" => 0, "params" => params }
  end

  def net_log(list_of_events)
    JSON.generate({ "constants" => { "logEventTypes" => EVENT_TYPE_BY_NAME }, "events" => list_of_events })
  end

  def read(text)
    AmberGameKit::Tooling::ReadWebSocketTransportsFromNetLog.new(text).perform
  end

  let(:h2_websocket_events) do
    [
      # The page itself on the same HTTP/2 session: not a WebSocket.
      event("HTTP2_SESSION_SEND_HEADERS", 7, { "stream_id" => 1, "headers" => [":method: GET", ":authority: 127.0.0.1:8443", ":path: /sample_game/"] }),
      # The URL request's own view of the CONNECT: counted once, from the session.
      event("HTTP_TRANSACTION_HTTP2_SEND_REQUEST_HEADERS", 9, { "headers" => [":method: CONNECT", ":protocol: websocket", ":path: /sample_game/ws"] }),
      event("HTTP2_SESSION_SEND_HEADERS", 7, { "stream_id" => 3, "headers" => [":method: CONNECT", ":authority: 127.0.0.1:8443", ":scheme: https",
                                                                                  ":path: /sample_game/ws", ":protocol: websocket", "sec-websocket-version: 13"] }),
      event("HTTP2_SESSION_RECV_HEADERS", 7, { "stream_id" => 1, "headers" => [":status: 200", "content-type: text/html"] }),
      event("HTTP2_SESSION_RECV_HEADERS", 7, { "stream_id" => 3, "headers" => [":status: 200"] }),
    ]
  end

  let(:h1_websocket_events) do
    [
      event("HTTP_TRANSACTION_SEND_REQUEST_HEADERS", 12, { "line" => "GET /sample_game/ws HTTP/1.1\r\n",
                                                           "headers" => ["Host: 127.0.0.1:8443", "Connection: Upgrade", "Upgrade: websocket", "Sec-WebSocket-Version: 13"] }),
      event("HTTP_TRANSACTION_READ_RESPONSE_HEADERS", 12, { "headers" => ["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade"] }),
      # A plain page load on HTTP/1.1: not a WebSocket.
      event("HTTP_TRANSACTION_SEND_REQUEST_HEADERS", 13, { "line" => "GET /sample_game/ HTTP/1.1\r\n", "headers" => ["Host: 127.0.0.1:4232"] }),
      event("HTTP_TRANSACTION_READ_RESPONSE_HEADERS", 13, { "headers" => ["HTTP/1.1 200 OK"] }),
    ]
  end

  it "reads an extended CONNECT on an HTTP/2 stream answered 200 as an h2 WebSocket" do
    assert_equal [{ "transport" => "h2", "authority" => "127.0.0.1:8443", "path" => "/sample_game/ws", "status" => 200 }],
                 read(net_log(h2_websocket_events))
  end

  it "reads an Upgrade answered 101 as an http/1.1 WebSocket, and skips plain requests" do
    assert_equal [{ "transport" => "http/1.1", "authority" => "127.0.0.1:8443", "path" => "/sample_game/ws", "status" => 101 }],
                 read(net_log(h1_websocket_events))
  end

  it "keeps the order Chrome opened them in, and leaves an unanswered one without a status" do
    unanswered = event("HTTP2_SESSION_SEND_HEADERS", 20, { "stream_id" => 1, "headers" => [":method: CONNECT", ":protocol: websocket",
                                                                                               ":authority: 127.0.0.1:9443", ":path: /sample_game/ws"] })
    list_of_websockets = read(net_log(h1_websocket_events + h2_websocket_events + [unanswered]))
    assert_equal %w[http/1.1 h2 h2], list_of_websockets.map { |websocket| websocket["transport"] }
    assert_nil list_of_websockets.last["status"]
  end

  it "reads a log Chrome did not finish up to its last whole event" do
    text = net_log(h2_websocket_events + h1_websocket_events)
    # Chrome stopped inside an event whose source object had already closed.
    unfinished = text.sub(/\]\}\z/, ",\n{\"time\":\"2\",\"source\":{\"id\":7,\"type\":1},\"params\":{\"headers\":[")
    assert_equal %w[h2 http/1.1], read(unfinished).map { |websocket| websocket["transport"] }
  end
  # Trimmed from the real logs of the check's first run on m4-mini-02
  # (chrome-headless-shell 158.0.8127.36, 2026-12-05): the host phone's
  # handshake events and its first few ordinary requests, each event as
  # Chrome wrote it. Chrome also logs an "HTTP/1.1 200" response line on the
  # URL request of every HTTP/2 answer, the CONNECT's included.
  def real_net_log(name)
    File.read(File.join(__dir__, "fixtures", "net_log", name))
  end

  it "reads a real Chrome 158 log's extended CONNECT, answered 200 on its HTTP/2 stream, as the one h2 WebSocket" do
    assert_equal [{ "transport" => "h2", "authority" => "127.0.0.1:54357", "path" => "/sample_game/ws", "status" => 200 }],
                 read(real_net_log("chrome_158_h2_websocket.json"))
  end

  it "reads a real Chrome 158 log's Upgrade answered 101 as the one http/1.1 WebSocket" do
    assert_equal [{ "transport" => "http/1.1", "authority" => "127.0.0.1:54365", "path" => "/sample_game/ws", "status" => 101 }],
                 read(real_net_log("chrome_158_http1_websocket.json"))
  end
end

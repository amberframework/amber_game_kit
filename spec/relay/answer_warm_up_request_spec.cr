require "./spec_helper"
require "file_utils"
require "../support/spec_certificate_chain"

{% skip_file if flag?(:gc_none) %}

# kit#20 review 2 MINOR 1: relay_link.js warms the TLS origin up with
# `GET <game base>warm_up`, which the kit answers itself with 204 and no work.

Amber::Server.configure do
  pipeline :answer_warm_up_request_spec do
  end

  routes :answer_warm_up_request_spec do
    websocket "/sample_game/ws", AmberGameKit::Relay::GameSocket
    # Game routes that end in warm_up but are not a game's base + warm_up.
    get "/rooms/:code/warm_up", AnswerWarmUpRequestSpec::RoomWarmUpController, :show
    get "/sample_game/rooms/:code/warm_up", AnswerWarmUpRequestSpec::RoomWarmUpController, :show
  end
end

module AnswerWarmUpRequestSpec
  WARM_UP_PATH = "/sample_game/warm_up"
  SOCKET_PATH  = "/sample_game/ws"

  # A game's own route whose path ends in warm_up.
  class RoomWarmUpController < Amber::Controller::Base
    def show
      "room #{params[:code]} warmed up by the game"
    end
  end

  # Runs the block with `server.http2` set as given, then restores it.
  def self.with_http2(is_enabled : Bool, allows_extended_connect : Bool = true, &) : Nil
    http2_settings = Amber.settings.server.http2
    was_enabled = http2_settings.enabled?
    was_extended_connect = http2_settings.allows_extended_connect?
    http2_settings.enabled = is_enabled
    http2_settings.allows_extended_connect = allows_extended_connect
    begin
      yield
    ensure
      http2_settings.enabled = was_enabled
      http2_settings.allows_extended_connect = was_extended_connect
    end
  end

  # A TLS socket to the listener with no ALPN offer, so it speaks HTTP/1.1,
  # whose reads give up after five seconds.
  def self.open_http1_tls_socket(port : Int32, ca_file : String) : IO
    context = HTTP::Client::TLSClientContext.new
    context.ca_certificates = ca_file
    tcp_socket = TCPSocket.new("127.0.0.1", port)
    tcp_socket.read_timeout = 5.seconds
    HTTP::Client.open_tls_socket(tcp_socket, context, "localhost")
  end

  # A relay's two listeners on free loopback ports, the TLS listener writing
  # its access log to a file and banning what *banned_address* names.
  class RelayWithAccessLog
    getter tls_port : Int32
    getter plain_port : Int32
    getter ca_file : String
    getter access_log_file : String
    getter serve : AmberGameKit::Relay::ServeOnPlainAndTlsListeners
    @directory : String

    def initialize(banned_address : String? = nil, new_connections_per_visitor_per_minute : Int32 = 90)
      @directory = File.tempname("kit-warm-up")
      chain = SpecCertificateChain.make(@directory)
      @ca_file = chain.ca_file
      @access_log_file = File.join(@directory, "access.log")
      blocklist_file = File.join(@directory, "blocklist.caddy")
      File.write(blocklist_file, banned_address ? "@agentc_banned client_ip #{banned_address}\n" : "")
      registry = spec_registry
      AmberGameKit::Relay.install(registry)
      tls_listener = AmberGameKit::Relay::TlsListenerSettings.new(host: "127.0.0.1", port: 0, key_file: chain.key_file,
        cert_file: chain.chain_file, access_log_file: @access_log_file, blocklist_file: blocklist_file,
        new_connections_per_visitor_per_minute: new_connections_per_visitor_per_minute)
      @serve = AmberGameKit::Relay::ServeOnPlainAndTlsListeners.new(Amber::Server.instance, tls_listener, registry, "127.0.0.1", 0)
      plain_address, tls_address = @serve.bind_both_listeners
      @plain_port = plain_address.port
      @tls_port = tls_address.port
      server = @serve.http_server
      spawn { server.listen }
    end

    # A client of the TLS listener that offers ALPN h2 and http/1.1, as
    # Chrome does, and trusts the spec CA.
    def tls_client : Amber::HTTP2::Client
      context = ::Beryl::TLS::Context::Client.new
      context.ca_certificates = ca_file
      Amber::HTTP2::Client.new("localhost", tls_port, context)
    end

    def plain_client : Amber::HTTP2::Client
      Amber::HTTP2::Client.new("127.0.0.1", plain_port)
    end

    def list_of_access_log_lines : Array(String)
      File.exists?(access_log_file) ? File.read_lines(access_log_file) : [] of String
    end

    def close : Nil
      serve.http_server.close
      FileUtils.rm_rf(@directory)
      AmberGameKit::Relay.forget_installed_registry_for_spec
    end
  end
end

describe AmberGameKit::Relay::AnswerWarmUpRequest do
  describe "#warm_up_request?" do
    it "is true only for a GET or HEAD of exactly a game's base + warm_up" do
      answer = AmberGameKit::Relay::AnswerWarmUpRequest.new(Set{"/sample_game/warm_up", "/quest/warm_up"})
      answer.warm_up_request?(HTTP::Request.new("GET", "/sample_game/warm_up")).should be_true
      answer.warm_up_request?(HTTP::Request.new("HEAD", "/quest/warm_up?x=1")).should be_true
      answer.warm_up_request?(HTTP::Request.new("POST", "/sample_game/warm_up")).should be_false
      answer.warm_up_request?(HTTP::Request.new("GET", "/sample_game/health")).should be_false
      answer.warm_up_request?(HTTP::Request.new("GET", "/sample_game/warm_up/more")).should be_false
      answer.warm_up_request?(HTTP::Request.new("GET", "/sample_game/rooms/ABCD/warm_up")).should be_false
      answer.warm_up_request?(HTTP::Request.new("GET", "/rooms/ABCD/warm_up")).should be_false
      answer.warm_up_request?(HTTP::Request.new("GET", "/other_game/warm_up")).should be_false
    end
  end

  describe ".for_game_socket_routes" do
    it "takes each game's base from its socket route, so /sample_game/ws gives /sample_game/warm_up" do
      answer = AmberGameKit::Relay::AnswerWarmUpRequest.for_game_socket_routes(Amber::Server.router)
      answer.collection_of_warm_up_paths.should eq(Set{"/sample_game/warm_up"})
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_path_for_socket_path("/ws").should eq("/warm_up")
    end
  end

  it "lets a game route such as /rooms/:code/warm_up reach the game on both listeners" do
    relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new
    plain_client = relay.plain_client
    tls_client = relay.tls_client
    begin
      {plain_client, tls_client}.each do |client|
        {"/rooms/ABCD/warm_up", "/sample_game/rooms/ABCD/warm_up"}.each do |path|
          response = client.get(path)
          response.status_code.should eq(200)
          response.body.should eq("room ABCD warmed up by the game")
        end
      end
    ensure
      plain_client.close
      tls_client.close
      relay.close
    end
  end

  it "answers <base>warm_up with 204 and no body over HTTP/2 on the TLS listener, leaving nothing open in the visitor ledger and writing no success line" do
    AnswerWarmUpRequestSpec.with_http2(true) do
      relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new
      client = relay.tls_client
      begin
        3.times do
          response = client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH)
          response.status_code.should eq(204)
          response.body.should be_empty
          response.version.should eq("HTTP/2")
        end
        relay.serve.guard.ledger.open_count.should eq(0)
        relay.list_of_access_log_lines.should be_empty
      ensure
        client.close
        relay.close
      end
    end
  end

  # kit#20 review 3 MINOR 2: warm-ups were the one unmetered path on the TLS
  # listener, and a flood of them left fail2ban nothing to read.
  it "counts each warm-up against the visitor's new connections per minute, so a flood draws a logged 429" do
    relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new(new_connections_per_visitor_per_minute: 1)
    client = relay.tls_client
    begin
      client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH).status_code.should eq(204)
      relay.list_of_access_log_lines.should be_empty
      refused = client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH)
      refused.status_code.should eq(429)
      refused.headers["Retry-After"]?.should eq("10")
      list_of_lines = relay.list_of_access_log_lines
      list_of_lines.size.should eq(1)
      line = AmberGameKit::Relay::AccessLogLine.from_json(list_of_lines.first)
      line.event.should eq("refused")
      line.status.should eq(429)
      line.reason.should eq("too_many_new")
      relay.serve.guard.ledger.open_count.should eq(0)
    ensure
      client.close
      relay.close
    end
  end

  it "answers <base>warm_up with 204 on the plain listener too, so every game served on both listeners has the route" do
    relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new
    client = relay.plain_client
    begin
      response = client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH)
      response.status_code.should eq(204)
      response.body.should be_empty
    ensure
      client.close
      relay.close
    end
  end

  it "still turns a banned visitor's warm-up away with 403 and logs the refusal" do
    relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new(banned_address: "127.0.0.1")
    client = relay.tls_client
    begin
      client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH).status_code.should eq(403)
      list_of_lines = relay.list_of_access_log_lines
      list_of_lines.size.should eq(1)
      AmberGameKit::Relay::AccessLogLine.from_json(list_of_lines.first).event.should eq("refused")
    ensure
      client.close
      relay.close
    end
  end
end

# kit#20 review 3 MAJOR 1: an idle HTTP/1.1 connection left by a warm-up cost
# the relay about 57 KiB and carried no WebSocket.
describe "AmberGameKit::Relay::AnswerWarmUpRequest's connection" do
  it "is closed by the server after the 204 over HTTP/1.1 on the TLS listener" do
    AnswerWarmUpRequestSpec.with_http2(false) do
      relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new
      io = AnswerWarmUpRequestSpec.open_http1_tls_socket(relay.tls_port, relay.ca_file)
      begin
        HTTP::Request.new("GET", AnswerWarmUpRequestSpec::WARM_UP_PATH, HTTP::Headers{"Host" => "localhost:#{relay.tls_port}"}).to_io(io)
        io.flush
        response = HTTP::Client::Response.from_io(io, ignore_body: true)
        response.status_code.should eq(204)
        response.headers["Connection"]?.should eq("close")
        io.read(Bytes.new(1)).should eq(0)
      ensure
        io.close
        relay.close
      end
    end
  end

  it "stays open over HTTP/2, so the WebSocket's extended CONNECT that follows runs on it" do
    AnswerWarmUpRequestSpec.with_http2(true) do
      relay = AnswerWarmUpRequestSpec::RelayWithAccessLog.new
      client = relay.tls_client
      begin
        response = client.get(AnswerWarmUpRequestSpec::WARM_UP_PATH)
        response.status_code.should eq(204)
        response.version.should eq("HTTP/2")
        response.headers["Connection"]?.should be_nil
        sleep 200.milliseconds
        relay.serve.http_server.http2_connection_count.should eq(1)
        session = client.open_websocket(AnswerWarmUpRequestSpec::SOCKET_PATH)
        session.closed?.should be_false
        relay.serve.http_server.http2_connection_count.should eq(1)
        session.close
      ensure
        client.close
        relay.close
      end
    end
  end
end

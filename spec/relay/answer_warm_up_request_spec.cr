require "./spec_helper"
require "file_utils"
require "../support/spec_certificate_chain"

{% skip_file if flag?(:gc_none) %}

# kit#20 review 2 MINOR 1: relay_link.js warms the TLS origin up with
# `GET <game base>warm_up`, which the kit answers itself with 204 and no work.
module AnswerWarmUpRequestSpec
  WARM_UP_PATH = "/sample_game/warm_up"

  # A relay's two listeners on free loopback ports, the TLS listener writing
  # its access log to a file and banning what *banned_address* names.
  class RelayWithAccessLog
    getter tls_port : Int32
    getter plain_port : Int32
    getter ca_file : String
    getter access_log_file : String
    getter serve : AmberGameKit::Relay::ServeOnPlainAndTlsListeners
    @directory : String

    def initialize(banned_address : String? = nil)
      @directory = File.tempname("kit-warm-up")
      chain = SpecCertificateChain.make(@directory)
      @ca_file = chain.ca_file
      @access_log_file = File.join(@directory, "access.log")
      blocklist_file = File.join(@directory, "blocklist.caddy")
      File.write(blocklist_file, banned_address ? "@agentc_banned client_ip #{banned_address}\n" : "")
      registry = spec_registry
      AmberGameKit::Relay.install(registry)
      # One new connection per visitor per minute: a warm-up that counted
      # would leave the next one a 429.
      tls_listener = AmberGameKit::Relay::TlsListenerSettings.new(host: "127.0.0.1", port: 0, key_file: chain.key_file,
        cert_file: chain.chain_file, access_log_file: @access_log_file, blocklist_file: blocklist_file,
        new_connections_per_visitor_per_minute: 1)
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
  describe ".warm_up_request?" do
    it "is true for a GET or HEAD of a path ending in /warm_up under any base" do
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_request?(HTTP::Request.new("GET", "/sample_game/warm_up")).should be_true
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_request?(HTTP::Request.new("HEAD", "/quest/warm_up?x=1")).should be_true
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_request?(HTTP::Request.new("POST", "/sample_game/warm_up")).should be_false
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_request?(HTTP::Request.new("GET", "/sample_game/health")).should be_false
      AmberGameKit::Relay::AnswerWarmUpRequest.warm_up_request?(HTTP::Request.new("GET", "/sample_game/warm_up/more")).should be_false
    end
  end

  it "answers <base>warm_up with 204 and no body over HTTP/2 on the TLS listener, writing no access log line and counting against no visitor limit" do
    http2_settings = Amber.settings.server.http2
    was_http2_enabled = http2_settings.enabled?
    was_extended_connect = http2_settings.allows_extended_connect?
    http2_settings.enabled = true
    http2_settings.allows_extended_connect = true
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
      http2_settings.enabled = was_http2_enabled
      http2_settings.allows_extended_connect = was_extended_connect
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

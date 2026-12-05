require "./spec_helper"

{% skip_file if flag?(:gc_none) %}

# Amber's test certificate, shipped with the amber shard.
private SPEC_TLS_DIRECTORY = File.expand_path("../../lib/amber/spec/amber/ssl", __DIR__)

describe AmberGameKit::Relay::ServeOnPlainAndTlsListeners do
  describe "#bind_both_listeners" do
    it "applies the server.gc_* collector settings, as Amber::Server#start does" do
      server_settings = Amber.settings.server
      divisor_setting_before = server_settings.gc_free_space_divisor
      divisor_before = LibAmberGC.get_free_space_divisor
      server_settings.gc_free_space_divisor = divisor_before == 2 ? 4 : 2
      tls_listener = AmberGameKit::Relay::TlsListenerSettings.new(host: "127.0.0.1", port: 0,
        key_file: File.join(SPEC_TLS_DIRECTORY, "key.pem"), cert_file: File.join(SPEC_TLS_DIRECTORY, "cert.pem"))
      serve = AmberGameKit::Relay::ServeOnPlainAndTlsListeners.new(Amber::Server.instance, tls_listener, spec_registry,
        plain_host: "127.0.0.1", plain_port: 0)
      begin
        serve.bind_both_listeners
        LibAmberGC.get_free_space_divisor.should eq server_settings.gc_free_space_divisor
      ensure
        serve.http_server.close
        server_settings.gc_free_space_divisor = divisor_setting_before
        LibAmberGC.set_free_space_divisor(divisor_before)
      end
    end

    # With HTTP/2 on, the listener offers h2 too (web_socket_transport_spec's
    # `#list_of_tls_alpn_protocols` specs cover both cases end to end).
    it "offers only http/1.1 in ALPN on the TLS listener when server.http2.enabled is false, so a client that offers h2 first still speaks HTTP/1.1" do
      http2_settings = Amber.settings.server.http2
      was_http2_enabled = http2_settings.enabled?
      http2_settings.enabled = false
      tls_listener = AmberGameKit::Relay::TlsListenerSettings.new(host: "127.0.0.1", port: 0,
        key_file: File.join(SPEC_TLS_DIRECTORY, "key.pem"), cert_file: File.join(SPEC_TLS_DIRECTORY, "cert.pem"))
      serve = AmberGameKit::Relay::ServeOnPlainAndTlsListeners.new(Amber::Server.instance, tls_listener, spec_registry,
        plain_host: "127.0.0.1", plain_port: 0)
      begin
        _plain_address, tls_address = serve.bind_both_listeners
        spawn { serve.http_server.listen }
        client_context = Beryl::TLS::Context::Client.new
        client_context.verify_mode = Beryl::TLS::VerifyMode::None
        client_context.alpn_protocols = ["h2", "http/1.1"]
        tcp_socket = TCPSocket.new("127.0.0.1", tls_address.port)
        tls_socket = Beryl::TLS::Socket::Client.new(tcp_socket, client_context, sync_close: true, hostname: "localhost")
        begin
          tls_socket.alpn_protocol.should eq "http/1.1"
        ensure
          tls_socket.close
        end
      ensure
        serve.http_server.close
        http2_settings.enabled = was_http2_enabled
      end
    end
  end
end

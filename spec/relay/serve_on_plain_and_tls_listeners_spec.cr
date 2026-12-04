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
  end
end

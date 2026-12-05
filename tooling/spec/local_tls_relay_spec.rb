require_relative "spec_helper"
require_relative "../local_tls_relay"

describe "local_tls_relay" do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    @certificates = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: @dir, list_of_addresses: ["127.0.0.1"]).perform
  end
  after { FileUtils.rm_rf(@dir) }

  def plan(**options)
    AmberGameKit::Tooling::PlanLocalTlsRelay.new(certificates: @certificates, certificate_directory: @dir,
                                                 game_url: "http://127.0.0.1:4232/sample_game/", **options)
  end

  it "points the relay's TLS listener at loopback with the local authority's server certificate" do
    environment = plan(tls_port: 9443).relay_environment
    assert_equal "127.0.0.1", environment["AMBER_TLS_LISTENER_HOST"]
    assert_equal "9443", environment["AMBER_TLS_LISTENER_PORT"]
    assert_equal File.join(@dir, "server.key"), environment["AMBER_TLS_LISTENER_KEY_FILE"]
    assert_equal File.join(@dir, "server.crt"), environment["AMBER_TLS_LISTENER_CERT_FILE"]
    refute environment.key?("AMBER_SERVER_PORT")
    assert_equal "4300", plan(plain_port: "4300").relay_environment["AMBER_SERVER_PORT"]
  end

  it "names the relay URL from the game's base path, and the Mac app's playtest arguments" do
    summary = plan.summary
    assert_equal "wss://127.0.0.1:8443/sample_game/ws", summary["relay_url"]
    assert_equal ["--playtest", "--relay-url", "wss://127.0.0.1:8443/sample_game/ws", "--relay-trust-anchor", @certificates.authority_path],
                 summary["mac_app_arguments"]
    assert_equal File.join(@dir, "authority.crt"), summary["authority_path"]
  end

  it "gives Chrome the server certificate's SPKI hash, the one --ignore-certificate-errors-spki-list compares" do
    key_der = OpenSSL::PKey::EC.new(File.read(File.join(@dir, "server.key"))).public_key
    spki = OpenSSL::ASN1::Sequence([
      OpenSSL::ASN1::Sequence([OpenSSL::ASN1::ObjectId("id-ecPublicKey"), OpenSSL::ASN1::ObjectId("prime256v1")]),
      OpenSSL::ASN1::BitString(key_der.to_bn.to_s(2))
    ]).to_der
    assert_equal Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(spki)), plan.chrome_trusted_spki
  end

  it "refuses a game URL without a path and one plain and TLS port" do
    assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::PlanLocalTlsRelay.new(certificates: @certificates, certificate_directory: @dir, game_url: "http://127.0.0.1:4232/")
    end
    assert_raises(AmberGameKit::Tooling::Refusal) { plan(tls_port: 4300, plain_port: 4300) }
  end
end

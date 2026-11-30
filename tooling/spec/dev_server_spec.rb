require_relative "spec_helper"
require_relative "../dev_server"

describe "dev_server" do
  include ToolingSpecHelper

  before { @dir = Dir.mktmpdir }
  after { FileUtils.rm_rf(@dir) }

  it "encodes a phone link as a QR code a reader decodes" do
    link = "https://192.168.1.23:4443/my_game/?join=ABCD"
    qr = AmberGameKit::Tooling::EncodeLinkAsQrCode.new(link).perform
    assert_equal 3, qr.version
    assert_equal 29, qr.list_of_rows.size
    zbarimg = ["/opt/homebrew/bin/zbarimg", "/usr/local/bin/zbarimg"].find { |path| File.executable?(path) }
    skip "zbarimg is not installed here" unless zbarimg
    png = File.join(@dir, "link.png")
    File.binwrite(png, qr.png)
    decoded, = Open3.capture2(zbarimg, "-q", "--raw", png)
    assert_equal link, decoded.strip
  end

  it "refuses a link longer than version 6 holds" do
    assert_raises(ArgumentError) { AmberGameKit::Tooling::EncodeLinkAsQrCode.new("x" * 135).perform }
  end

  it "makes a local authority once and a server certificate for every address" do
    first = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: @dir, list_of_addresses: ["127.0.0.1", "10.0.0.5"]).perform
    assert first.server_certificate.verify(first.authority_certificate.public_key)
    names = first.server_certificate.extensions.find { |extension| extension.oid == "subjectAltName" }.to_s
    assert_includes names, "10.0.0.5"
    assert_equal "600", format("%o", File.stat(File.join(@dir, "authority.key")).mode & 0o777)
    second = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: @dir, list_of_addresses: ["127.0.0.1", "10.0.0.6"]).perform
    assert_equal first.authority_certificate.to_pem, second.authority_certificate.to_pem
    assert_includes second.server_certificate.extensions.find { |extension| extension.oid == "subjectAltName" }.to_s, "10.0.0.6"
  end
end

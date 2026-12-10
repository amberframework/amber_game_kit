require_relative "spec_helper"
require_relative "../p256_private_key_file"
require_relative "../dev_server"

# Keys built from a chosen scalar, written the way LibreSSL writes them (the
# scalar without its leading zero bytes), so the short case is made on
# purpose rather than waited for (about 1 key in 250).
module P256KeySpec
  GROUP = OpenSSL::PKey::EC::Group.new("prime256v1")
  # A scalar whose first byte is zero: 0x00 then 31 bytes of 0x5a.
  LEADING_ZERO_SCALAR_HEX = "00" + "5a" * 31
  # A scalar whose first byte is not zero: 32 bytes of 0x7b.
  FULL_WIDTH_SCALAR_HEX = "7b" * 32

  # SEC 1 DER holding the scalar's minimal big-endian bytes, as LibreSSL 3.3.6 writes it.
  def self.minimal_der(scalar_hex)
    scalar = OpenSSL::BN.new(scalar_hex, 16)
    public_point = GROUP.generator.mul(scalar)
    OpenSSL::ASN1::Sequence.new([
      OpenSSL::ASN1::Integer.new(1),
      OpenSSL::ASN1::OctetString.new(scalar.to_s(2)),
      OpenSSL::ASN1::ObjectId.new("prime256v1", 0, :EXPLICIT, :CONTEXT_SPECIFIC),
      OpenSSL::ASN1::BitString.new(public_point.to_bn(:uncompressed).to_s(2), 1, :EXPLICIT, :CONTEXT_SPECIFIC)
    ]).to_der
  end

  def self.minimal_pem(scalar_hex)
    AmberGameKit::Tooling::P256PrivateKeyFile.pem_block(minimal_der(scalar_hex), "EC PRIVATE KEY")
  end

  def self.key(scalar_hex)
    OpenSSL::PKey::EC.new(minimal_der(scalar_hex))
  end

  def self.scalar_bytes(pem)
    der = OpenSSL::ASN1.decode(pem.lines.reject { |line| line.start_with?("-----") }.join.unpack1("m"))
    der.value[1].value
  end
end

describe "P256PrivateKeyFile" do
  include ToolingSpecHelper

  before { @dir = Dir.mktmpdir }
  after { FileUtils.rm_rf(@dir) }

  it "writes a scalar with a leading zero byte as 32 bytes, and reads back the same key" do
    short_pem = P256KeySpec.minimal_pem(P256KeySpec::LEADING_ZERO_SCALAR_HEX)
    assert_equal 31, P256KeySpec.scalar_bytes(short_pem).bytesize
    refute AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(short_pem)

    key = P256KeySpec.key(P256KeySpec::LEADING_ZERO_SCALAR_HEX)
    pem = AmberGameKit::Tooling::P256PrivateKeyFile.pem(key)
    scalar = P256KeySpec.scalar_bytes(pem)
    assert_equal 32, scalar.bytesize
    assert_equal P256KeySpec::LEADING_ZERO_SCALAR_HEX, scalar.unpack1("H*")
    assert AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(pem)
    reread = OpenSSL::PKey::EC.new(pem)
    assert_equal key.private_key, reread.private_key
    assert_equal key.public_key.to_bn, reread.public_key.to_bn
  end

  it "writes a key whose scalar is already 32 bytes exactly as OpenSSL does" do
    key = P256KeySpec.key(P256KeySpec::FULL_WIDTH_SCALAR_HEX)
    pem = AmberGameKit::Tooling::P256PrivateKeyFile.pem(key)
    assert_equal P256KeySpec.minimal_der(P256KeySpec::FULL_WIDTH_SCALAR_HEX), AmberGameKit::Tooling::P256PrivateKeyFile.der(key)
    assert_equal key.to_der, AmberGameKit::Tooling::P256PrivateKeyFile.der(key)
    assert_equal P256KeySpec::FULL_WIDTH_SCALAR_HEX, P256KeySpec.scalar_bytes(pem).unpack1("H*")
  end

  it "rewrites a saved 31-byte key file at 32 bytes and leaves a 32-byte one untouched" do
    short_path = write_file(File.join(@dir, "short.key"), P256KeySpec.minimal_pem(P256KeySpec::LEADING_ZERO_SCALAR_HEX))
    key = AmberGameKit::Tooling::P256PrivateKeyFile.rewrite_to_full_width(short_path)
    assert_equal OpenSSL::BN.new(P256KeySpec::LEADING_ZERO_SCALAR_HEX, 16), key.private_key
    assert_equal 32, P256KeySpec.scalar_bytes(File.read(short_path)).bytesize
    assert_equal "600", format("%o", File.stat(short_path).mode & 0o777)

    full_text = P256KeySpec.minimal_pem(P256KeySpec::FULL_WIDTH_SCALAR_HEX)
    full_path = write_file(File.join(@dir, "full.key"), full_text)
    AmberGameKit::Tooling::P256PrivateKeyFile.rewrite_to_full_width(full_path)
    assert_equal full_text, File.read(full_path)
  end

  it "reads the scalar width of a PKCS #8 file" do
    short_key = P256KeySpec.key(P256KeySpec::LEADING_ZERO_SCALAR_HEX)
    algorithm = OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::ObjectId.new("id-ecPublicKey"), OpenSSL::ASN1::ObjectId.new("prime256v1")])
    [[P256KeySpec.minimal_der(P256KeySpec::LEADING_ZERO_SCALAR_HEX), false],
     [AmberGameKit::Tooling::P256PrivateKeyFile.der(short_key), true]].each do |inner, is_full_width|
      private_key_info = OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::Integer.new(0), algorithm, OpenSSL::ASN1::OctetString.new(inner)]).to_der
      pem = AmberGameKit::Tooling::P256PrivateKeyFile.pem_block(private_key_info, "PRIVATE KEY")
      assert_equal is_full_width, AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(pem)
    end
  end

  it "replaces a dev server key saved 31 bytes long and keeps its certificates" do
    directory = File.join(@dir, "dev_certs")
    first = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: directory, list_of_addresses: ["127.0.0.1"]).perform
    server_key_path = File.join(directory, "server.key")
    authority_key_path = File.join(directory, "authority.key")
    assert AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(File.read(server_key_path))
    # A server key saved 31 bytes long by an earlier kit.
    File.write(server_key_path, P256KeySpec.minimal_pem(P256KeySpec::LEADING_ZERO_SCALAR_HEX))
    authority_text = File.read(authority_key_path)

    second = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: directory, list_of_addresses: ["127.0.0.1"]).perform
    assert_equal 32, P256KeySpec.scalar_bytes(File.read(server_key_path)).bytesize
    assert_equal OpenSSL::BN.new(P256KeySpec::LEADING_ZERO_SCALAR_HEX, 16), second.server_key.private_key
    assert_equal authority_text, File.read(authority_key_path)
    assert_equal first.authority_certificate.to_pem, second.authority_certificate.to_pem
  end
end

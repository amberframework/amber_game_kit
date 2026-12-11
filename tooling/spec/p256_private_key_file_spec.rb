require_relative "spec_helper"
require "minitest/mock"
require_relative "../p256_private_key_file"
require_relative "../dev_server"

# Keys built from a chosen scalar, written the way LibreSSL writes them (the
# scalar without its leading zero bytes), so the short case is made on
# purpose rather than waited for (about 1 key in 250).
module P256KeySpec
  GROUP = OpenSSL::PKey::EC::Group.new("prime256v1")
  # A scalar whose first byte is zero: 0x00 then 31 bytes of 0x5a.
  LEADING_ZERO_SCALAR_HEX = "00" + "5a" * 31
  # A second leading-zero scalar, for a second saved key: 0x00 then 31 bytes of 0x3c.
  OTHER_LEADING_ZERO_SCALAR_HEX = "00" + "3c" * 31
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

  it "rewrites dev server keys saved 31 bytes long and keeps the certificates issued for them" do
    directory = File.join(@dir, "dev_certs")
    FileUtils.mkdir_p(directory, mode: 0o700)
    authority_key_path = File.join(directory, "authority.key")
    server_key_path = File.join(directory, "server.key")
    short_authority_text = P256KeySpec.minimal_pem(P256KeySpec::LEADING_ZERO_SCALAR_HEX)
    short_server_text = P256KeySpec.minimal_pem(P256KeySpec::OTHER_LEADING_ZERO_SCALAR_HEX)
    # Both keys saved 31 bytes long by an earlier kit, before its certificates were made.
    write_file(authority_key_path, short_authority_text)
    write_file(server_key_path, short_server_text)
    first = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: directory, list_of_addresses: ["127.0.0.1"]).perform
    # The earlier kit kept writing them short, so the next run finds short keys beside saved certificates.
    write_file(authority_key_path, short_authority_text)
    write_file(server_key_path, short_server_text)

    second = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: directory, list_of_addresses: ["127.0.0.1"]).perform
    [[authority_key_path, P256KeySpec::LEADING_ZERO_SCALAR_HEX], [server_key_path, P256KeySpec::OTHER_LEADING_ZERO_SCALAR_HEX]].each do |path, scalar_hex|
      assert_equal scalar_hex, P256KeySpec.scalar_bytes(File.read(path)).unpack1("H*")
      assert_equal "600", format("%o", File.stat(path).mode & 0o777)
    end
    assert_equal OpenSSL::BN.new(P256KeySpec::OTHER_LEADING_ZERO_SCALAR_HEX, 16), second.server_key.private_key
    assert_equal first.authority_certificate.to_pem, second.authority_certificate.to_pem
    assert_equal first.server_certificate.to_pem, second.server_certificate.to_pem
    assert second.server_certificate.check_private_key(second.server_key)
    assert second.server_certificate.verify(second.authority_certificate.public_key)
    assert second.authority_certificate.check_private_key(OpenSSL::PKey::EC.new(File.read(authority_key_path)))
  end

  it "refuses a key that is not P-256" do
    key = OpenSSL::PKey::EC.generate("secp384r1")
    error = assert_raises(ArgumentError) { AmberGameKit::Tooling::P256PrivateKeyFile.der(key) }
    assert_equal "not a P-256 key (secp384r1)", error.message
    assert_raises(ArgumentError) { AmberGameKit::Tooling::P256PrivateKeyFile.pem(key) }
  end

  it "refuses a saved key that is not P-256 and leaves the file as it was" do
    text = OpenSSL::PKey::EC.generate("secp384r1").to_pem
    path = write_file(File.join(@dir, "p384.key"), text)
    error = assert_raises(ArgumentError) { AmberGameKit::Tooling::P256PrivateKeyFile.rewrite_to_full_width(path) }
    assert_equal "#{path} is not a P-256 key (secp384r1)", error.message
    assert_equal text, File.read(path)
    assert_equal ["p384.key"], Dir.children(@dir)
  end

  it "is not full width for text that is not a key" do
    refute AmberGameKit::Tooling::P256PrivateKeyFile.full_width?("")
    certificates = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: File.join(@dir, "certs"), list_of_addresses: ["127.0.0.1"]).perform
    refute AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(certificates.authority_certificate.to_pem)
    refute AmberGameKit::Tooling::P256PrivateKeyFile.full_width?(AmberGameKit::Tooling::P256PrivateKeyFile.pem_block("not der", "EC PRIVATE KEY"))
  end

  it "replaces a key file whole, readable by its owner only, and leaves no temporary file" do
    path = write_file(File.join(@dir, "server.key"), "old contents\n")
    File.chmod(0o644, path)
    key = P256KeySpec.key(P256KeySpec::FULL_WIDTH_SCALAR_HEX)
    AmberGameKit::Tooling::P256PrivateKeyFile.write(path, key)
    assert_equal AmberGameKit::Tooling::P256PrivateKeyFile.pem(key), File.read(path)
    assert_equal "600", format("%o", File.stat(path).mode & 0o777)
    assert_equal ["server.key"], Dir.children(@dir)
  end

  it "keeps the saved key whole when writing the new one fails" do
    path = write_file(File.join(@dir, "authority.key"), "saved key\n")
    key = P256KeySpec.key(P256KeySpec::FULL_WIDTH_SCALAR_HEX)
    real_open = File.method(:open)
    # The disk fills after the temporary file is created.
    failing_open = lambda do |*arguments, &block|
      real_open.call(*arguments) do |file|
        file.define_singleton_method(:write) { |*| raise Errno::ENOSPC }
        block.call(file)
      end
    end
    File.stub(:open, failing_open) do
      assert_raises(Errno::ENOSPC) { AmberGameKit::Tooling::P256PrivateKeyFile.write(path, key) }
    end
    assert_equal "saved key\n", File.read(path)
    assert_equal ["authority.key"], Dir.children(@dir)
  end
end

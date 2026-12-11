require "./spec_helper"
require "file_utils"
require "../support/spec_certificate_chain"

# The spec chain's key files carry a 32-byte P-256 scalar whatever its first
# byte, since Beryl refuses any other length. The leading-zero scalar is made
# on purpose, not waited for.
module SpecCertificateChainSpec
  LEADING_ZERO_SCALAR = Bytes.new(32) { |index| index == 0 ? 0x00_u8 : 0x5a_u8 }
  FULL_WIDTH_SCALAR   = Bytes.new(32, 0x7b_u8)

  # The SEC 1 file LibreSSL's openssl writes for LEADING_ZERO_SCALAR: the
  # scalar 31 bytes long, without its leading zero.
  def self.short_sec1_pem : String
    key = Beryl::Crypto::V1::P256::PrivateKey.new(LEADING_ZERO_SCALAR)
    der = IO::Memory.new
    der.write(Bytes[0x30, 0x76, 0x02, 0x01, 0x01, 0x04, 0x1f])
    der.write(LEADING_ZERO_SCALAR[1, 31])
    der.write(Bytes[0xa0, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0xa1, 0x44, 0x03, 0x42, 0x00])
    der.write(key.public_key.to_uncompressed)
    Beryl::Encoding::PEM.encode(der.to_slice, label: "EC PRIVATE KEY")
  end

  def self.p256_key(pem : String) : Beryl::Crypto::V1::P256::PrivateKey
    Beryl::Certificates::PrivateKeyFile.read_pem(pem).should be_a(Beryl::Crypto::V1::P256::PrivateKey)
  end

  def self.openssl_reads?(pem : String, directory : String) : Bool
    path = File.join(directory, "key.pem")
    File.write(path, pem)
    Process.run("openssl", ["pkey", "-in", path, "-noout"], output: Process::Redirect::Close, error: Process::Redirect::Close).success?
  end
end

describe SpecCertificateChain do
  directory = File.join(Dir.tempdir, "kit-spec-chain-keys-#{Process.pid}")
  before_each { Dir.mkdir_p(directory) }
  after_each { FileUtils.rm_rf(directory) }

  it "is refused by Beryl when a scalar's leading zero byte is dropped, as LibreSSL writes it" do
    expect_raises(Beryl::Certificates::UnsupportedKey, "a P-256 private key is 32 bytes, not 31") do
      SpecCertificateChainSpec.p256_key(SpecCertificateChainSpec.short_sec1_pem)
    end
  end

  it "writes a scalar with a leading zero byte as 32 bytes, which Beryl and openssl read" do
    pem = SpecCertificateChain.private_key_pem(Beryl::Crypto::V1::P256::PrivateKey.new(SpecCertificateChainSpec::LEADING_ZERO_SCALAR))
    Beryl::Encoding::PEM.decode(pem, label: "PRIVATE KEY").first.size.should eq(138)
    SpecCertificateChainSpec.p256_key(pem).to_slice.should eq(SpecCertificateChainSpec::LEADING_ZERO_SCALAR)
    SpecCertificateChainSpec.openssl_reads?(pem, directory).should be_true
  end

  it "writes a scalar with a nonzero first byte unchanged, which Beryl and openssl read" do
    key = Beryl::Crypto::V1::P256::PrivateKey.new(SpecCertificateChainSpec::FULL_WIDTH_SCALAR)
    pem = SpecCertificateChain.private_key_pem(key)
    reread = SpecCertificateChainSpec.p256_key(pem)
    reread.to_slice.should eq(SpecCertificateChainSpec::FULL_WIDTH_SCALAR)
    reread.public_key.should eq(key.public_key)
    # The wipe after writing reaches only the copies, never the caller's key.
    key.to_slice.should eq(SpecCertificateChainSpec::FULL_WIDTH_SCALAR)
    SpecCertificateChainSpec.openssl_reads?(pem, directory).should be_true
  end

  it "makes a leaf key Beryl reads, with the leaf certificate for that key" do
    chain = SpecCertificateChain.make(directory)
    pem = File.read(chain.key_file)
    SpecCertificateChainSpec.p256_key(pem).to_slice.size.should eq(32)
    Beryl::TLS::CertifiedKey.from_pem(File.read(chain.chain_file), pem).should be_a(Beryl::TLS::CertifiedKey)
  end
end

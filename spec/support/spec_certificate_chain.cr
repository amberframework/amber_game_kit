require "beryl"

# A throwaway CA and a localhost leaf (P-256) it signed, for specs that serve
# TLS 1.3 on loopback. Made at spec time, so no private key is committed: the
# keys come from Beryl and the certificates from the openssl command. The
# relay specs and the relay_load specs both require it.
struct SpecCertificateChain
  # PKCS #8 PrivateKeyInfo (RFC 5958) of a P-256 key, up to its scalar:
  # version 0, id-ecPublicKey with prime256v1, then an OCTET STRING holding
  # an ECPrivateKey (RFC 5915) of version 1 and a 32-byte OCTET STRING.
  P256_PRIVATE_KEY_INFO_HEAD = Bytes[
    0x30, 0x81, 0x87, 0x02, 0x01, 0x00,
    0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
    0x04, 0x6d, 0x30, 0x6b, 0x02, 0x01, 0x01, 0x04, 0x20,
  ]
  # What follows the scalar: the [1] public key, a 65-byte uncompressed point.
  P256_PUBLIC_KEY_HEAD = Bytes[0xa1, 0x44, 0x03, 0x42, 0x00]

  # The CA certificate a client trusts.
  getter ca_file : String
  # The leaf certificate (localhost, 127.0.0.1) a listener serves.
  getter chain_file : String
  getter key_file : String

  def initialize(@ca_file : String, @chain_file : String, @key_file : String)
  end

  # Writes the CA, the leaf and its key into *directory*.
  def self.make(directory : String) : self
    Dir.mkdir_p(directory)
    extensions_file = File.join(directory, "ext.cnf")
    File.write(extensions_file, <<-CNF)
      [req]
      distinguished_name = dn
      [dn]
      [root]
      basicConstraints = critical,CA:TRUE
      keyUsage = critical,keyCertSign,cRLSign
      subjectKeyIdentifier = hash
      [leaf]
      basicConstraints = critical,CA:FALSE
      keyUsage = critical,digitalSignature
      extendedKeyUsage = serverAuth
      subjectAltName = DNS:localhost,IP:127.0.0.1
      subjectKeyIdentifier = hash
      authorityKeyIdentifier = keyid:always
      CNF
    root_key = File.join(directory, "root.key")
    leaf_request = File.join(directory, "leaf.csr")
    chain = new(File.join(directory, "ca.pem"), File.join(directory, "localhost_chain.pem"), File.join(directory, "localhost_private_key.pem"))
    File.write(root_key, private_key_pem(Beryl::Crypto::V1::P256::PrivateKey.generate))
    File.write(chain.key_file, private_key_pem(Beryl::Crypto::V1::P256::PrivateKey.generate))
    run_openssl(directory, ["req", "-new", "-x509", "-sha256", "-key", root_key, "-out", chain.ca_file, "-days", "30",
                            "-subj", "/CN=Kit spec root CA", "-config", extensions_file, "-extensions", "root"])
    run_openssl(directory, ["req", "-new", "-key", chain.key_file, "-out", leaf_request, "-subj", "/CN=localhost",
                            "-config", extensions_file])
    run_openssl(directory, ["x509", "-req", "-sha256", "-in", leaf_request, "-CA", chain.ca_file, "-CAkey", root_key,
                            "-set_serial", "3", "-out", chain.chain_file, "-days", "30", "-extfile", extensions_file, "-extensions", "leaf"])
    chain
  end

  # *key* as a PKCS #8 PEM file whose scalar is always 32 bytes. The openssl
  # command on macOS (LibreSSL) drops a scalar's leading zero bytes when it
  # writes a key, about 1 key in 250, and Beryl refuses a P-256 scalar that
  # is not 32 bytes.
  def self.private_key_pem(key : Beryl::Crypto::V1::P256::PrivateKey) : String
    scalar = key.to_slice
    der = IO::Memory.new
    der.write(P256_PRIVATE_KEY_INFO_HEAD)
    der.write(scalar)
    der.write(P256_PUBLIC_KEY_HEAD)
    der.write(key.public_key.to_uncompressed)
    Beryl::Encoding::PEM.encode(der.to_slice, label: "PRIVATE KEY")
  ensure
    scalar.fill(0_u8) if scalar
    der.to_slice.fill(0_u8) if der
  end

  private def self.run_openssl(directory : String, list_of_arguments : Array(String)) : Nil
    output = IO::Memory.new
    status = Process.run("openssl", list_of_arguments, chdir: directory, output: output, error: output)
    raise "openssl #{list_of_arguments.first} failed: #{output}" unless status.success?
  end
end

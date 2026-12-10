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
  P256_PUBLIC_KEY_HEAD             = Bytes[0xa1, 0x44, 0x03, 0x42, 0x00]
  P256_SCALAR_BYTESIZE             = 32
  P256_UNCOMPRESSED_POINT_BYTESIZE = 65
  # The whole PrivateKeyInfo: 3 + 135 bytes.
  P256_PRIVATE_KEY_INFO_BYTESIZE = P256_PRIVATE_KEY_INFO_HEAD.size + P256_SCALAR_BYTESIZE +
                                   P256_PUBLIC_KEY_HEAD.size + P256_UNCOMPRESSED_POINT_BYTESIZE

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
    write_new_private_key(root_key)
    write_new_private_key(chain.key_file)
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
  # is not 32 bytes. The DER is built in one buffer of its final size, so no
  # copy of the scalar is left behind by a growing buffer, and the buffer and
  # the scalar copy are wiped through Beryl's volatile wipe.
  def self.private_key_pem(key : Beryl::Crypto::V1::P256::PrivateKey) : String
    scalar = key.to_slice
    der = Bytes.new(P256_PRIVATE_KEY_INFO_BYTESIZE)
    rest = der
    {P256_PRIVATE_KEY_INFO_HEAD, scalar, P256_PUBLIC_KEY_HEAD, key.public_key.to_uncompressed}.each do |part|
      part.copy_to(rest)
      rest += part.size
    end
    Beryl::Encoding::PEM.encode(der, label: "PRIVATE KEY")
  ensure
    Beryl::Crypto::SecretWiping.wipe(scalar) if scalar
    Beryl::Crypto::SecretWiping.wipe(der) if der
  end

  # Generates a P-256 key, writes it to *path* and wipes the key.
  private def self.write_new_private_key(path : String) : Nil
    key = Beryl::Crypto::V1::P256::PrivateKey.generate
    File.write(path, private_key_pem(key))
  ensure
    key.wipe if key
  end

  private def self.run_openssl(directory : String, list_of_arguments : Array(String)) : Nil
    output = IO::Memory.new
    status = Process.run("openssl", list_of_arguments, chdir: directory, output: output, error: output)
    raise "openssl #{list_of_arguments.first} failed: #{output}" unless status.success?
  end
end

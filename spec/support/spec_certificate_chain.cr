# A throwaway CA and a localhost leaf (P-256) it signed, for specs that serve
# TLS 1.3 on loopback. Made with the openssl command at spec time, so no
# private key is committed. The relay specs and the relay_load specs both
# require it.
struct SpecCertificateChain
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
    leaf_ec_key = File.join(directory, "leaf_ec.key")
    leaf_request = File.join(directory, "leaf.csr")
    chain = new(File.join(directory, "ca.pem"), File.join(directory, "localhost_chain.pem"), File.join(directory, "localhost_private_key.pem"))
    run_openssl(directory, ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", root_key])
    run_openssl(directory, ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", leaf_ec_key])
    run_openssl(directory, ["req", "-new", "-x509", "-sha256", "-key", root_key, "-out", chain.ca_file, "-days", "30",
                            "-subj", "/CN=Kit spec root CA", "-config", extensions_file, "-extensions", "root"])
    run_openssl(directory, ["req", "-new", "-key", leaf_ec_key, "-out", leaf_request, "-subj", "/CN=localhost",
                            "-config", extensions_file])
    run_openssl(directory, ["x509", "-req", "-sha256", "-in", leaf_request, "-CA", chain.ca_file, "-CAkey", root_key,
                            "-set_serial", "3", "-out", chain.chain_file, "-days", "30", "-extfile", extensions_file, "-extensions", "leaf"])
    run_openssl(directory, ["pkcs8", "-topk8", "-nocrypt", "-in", leaf_ec_key, "-out", chain.key_file])
    chain
  end

  private def self.run_openssl(directory : String, list_of_arguments : Array(String)) : Nil
    output = IO::Memory.new
    status = Process.run("openssl", list_of_arguments, chdir: directory, output: output, error: output)
    raise "openssl #{list_of_arguments.first} failed: #{output}" unless status.success?
  end
end

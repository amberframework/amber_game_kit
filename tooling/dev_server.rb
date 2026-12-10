#!/usr/bin/ruby
# Serves a game's web/ over HTTPS (TLS 1.3 only) on this machine, so phones on
# the same network can play it while it is built.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/dev_server.rb [--port 4443] [--phones] [--relay]
#
# The page is served at https://<this machine>:<port>/<game>/ from web/.
# A local certificate authority and a server certificate for localhost and
# this machine's network addresses are made once in ~/.amber_game_kit/dev_certs/
# (the authority's key never leaves that folder). --phones prints the steps
# to trust that authority on a phone, the link, and a QR code of the link
# (also saved as build/dev_server/phone_link.png). --relay also starts
# config/tooling.json serve_command and stops it on exit.
require_relative "kit_tooling"
require_relative "qr_code"
require_relative "p256_private_key_file"
require "fileutils"
require "openssl"
require "socket"
require "webrick"
require "webrick/https"

module AmberGameKit
  module Tooling
    # Makes (once) and loads the local authority and the server certificate.
    class PrepareDevCertificates
      attr_reader :authority_certificate, :server_certificate, :server_key

      def initialize(directory:, list_of_addresses:)
        @directory = directory
        @list_of_addresses = list_of_addresses
      end

      def perform
        FileUtils.mkdir_p(@directory, mode: 0o700)
        authority_key = load_or_create_key("authority.key")
        @authority_certificate = load_or_create_authority(authority_key)
        @server_key = load_or_create_key("server.key")
        @server_certificate = current_server_certificate || create_server_certificate(authority_key)
        self
      end

      def authority_path
        File.join(@directory, "authority.crt")
      end

      private

      def load_or_create_key(name)
        path = File.join(@directory, name)
        # A key saved before the kit padded scalars may be 31 bytes, which
        # Beryl refuses; it is rewritten at 32 bytes, so its certificates
        # (and a phone's trust in the authority) still hold.
        return P256PrivateKeyFile.rewrite_to_full_width(path) if File.exist?(path)
        key = OpenSSL::PKey::EC.new(P256PrivateKeyFile::CURVE_NAME).tap(&:generate_key)
        P256PrivateKeyFile.write(path, key)
        key
      end

      def load_or_create_authority(key)
        return OpenSSL::X509::Certificate.new(File.read(authority_path)) if File.exist?(authority_path)
        name = OpenSSL::X509::Name.parse("/CN=Amber Game Kit local development (#{Socket.gethostname})")
        certificate = new_certificate(name, name, key, 825)
        extensions = OpenSSL::X509::ExtensionFactory.new(certificate, certificate)
        certificate.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE,pathlen:0", true))
        certificate.add_extension(extensions.create_extension("keyUsage", "keyCertSign,cRLSign", true))
        certificate.add_extension(extensions.create_extension("subjectKeyIdentifier", "hash"))
        certificate.sign(key, OpenSSL::Digest::SHA256.new)
        File.write(authority_path, certificate.to_pem)
        certificate
      end

      # The saved server certificate, while it still names every address.
      def current_server_certificate
        path = File.join(@directory, "server.crt")
        return nil unless File.exist?(path)
        certificate = OpenSSL::X509::Certificate.new(File.read(path))
        names = certificate.extensions.find { |extension| extension.oid == "subjectAltName" }.to_s
        is_current = certificate.not_after > Time.now + 86_400 && @list_of_addresses.all? { |address| names.include?(address) }
        is_current ? certificate : nil
      end

      def create_server_certificate(authority_key)
        certificate = new_certificate(OpenSSL::X509::Name.parse("/CN=localhost"), @authority_certificate.subject, @server_key, 397)
        extensions = OpenSSL::X509::ExtensionFactory.new(@authority_certificate, certificate)
        list_of_names = ["DNS:localhost"] + @list_of_addresses.map { |address| "IP:#{address}" }
        certificate.add_extension(extensions.create_extension("subjectAltName", list_of_names.join(",")))
        certificate.add_extension(extensions.create_extension("extendedKeyUsage", "serverAuth"))
        certificate.add_extension(extensions.create_extension("basicConstraints", "CA:FALSE", true))
        certificate.sign(authority_key, OpenSSL::Digest::SHA256.new)
        File.write(File.join(@directory, "server.crt"), certificate.to_pem)
        certificate
      end

      def new_certificate(subject, issuer, key, days)
        certificate = OpenSSL::X509::Certificate.new
        certificate.version = 2
        certificate.serial = OpenSSL::BN.rand(64)
        certificate.subject = subject
        certificate.issuer = issuer
        certificate.public_key = key
        certificate.not_before = Time.now - 60
        certificate.not_after = Time.now + days * 86_400
        certificate
      end
    end

    # This machine's IPv4 addresses on the local network, plus loopback.
    def self.local_addresses
      list = Socket.ip_address_list.select { |address| address.ipv4? && !address.ipv4_loopback? && !address.ip_address.start_with?("169.254.") }
      ["127.0.0.1"] + list.map(&:ip_address).uniq
    end

    def self.phone_guide(link, authority_path)
      <<~TEXT
        Phones on this network: #{link}
        To trust this computer's certificate once per phone:
          iPhone: open #{link.sub(%r{/[^/]*/\z}, "/")}amber_game_kit_dev_authority.crt in Safari, allow the profile download,
                  install it in Settings > General > VPN & Device Management, then turn on full trust in
                  Settings > General > About > Certificate Trust Settings.
          Android: open the same link in Chrome, then Settings > Security > Encryption & credentials >
                  Install a certificate > CA certificate, and pick the download.
        The authority lives in #{File.dirname(authority_path)}; delete that folder to stop trusting it everywhere.
      TEXT
    end

    # Starts the TLS 1.3 file server for web/.
    def self.dev_https_server(web_dir:, game:, port:, certificates:)
      server = WEBrick::HTTPServer.new(
        Port: port, BindAddress: "0.0.0.0", SSLEnable: true, SSLCertificate: certificates.server_certificate,
        SSLPrivateKey: certificates.server_key, SSLExtraChainCert: [certificates.authority_certificate],
        AccessLog: [], Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN)
      )
      # Ruby 2.6 has no TLS1_3_VERSION constant; 0x0304 is TLS 1.3.
      server.ssl_context.min_version = defined?(OpenSSL::SSL::TLS1_3_VERSION) ? OpenSSL::SSL::TLS1_3_VERSION : 0x0304
      server.mount("/#{game}", WEBrick::HTTPServlet::FileHandler, web_dir, FancyIndexing: false)
      server.mount_proc("/amber_game_kit_dev_authority.crt") do |_request, response|
        response["Content-Type"] = "application/x-x509-ca-cert"
        response.body = certificates.authority_certificate.to_der
      end
      server
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    game = config["game"] || File.basename(game_root)
    port = AmberGameKit::Tooling.take_option(arguments, "--port", "4443").to_i
    addresses = AmberGameKit::Tooling.local_addresses
    certificates = AmberGameKit::Tooling::PrepareDevCertificates.new(
      directory: File.expand_path("~/.amber_game_kit/dev_certs"), list_of_addresses: addresses
    ).perform
    link = "https://#{addresses[1] || addresses[0]}:#{port}/#{game}/"
    if AmberGameKit::Tooling.take_flag?(arguments, "--phones")
      qr = AmberGameKit::Tooling::EncodeLinkAsQrCode.new(link).perform
      FileUtils.mkdir_p(File.join(game_root, "build", "dev_server"))
      File.binwrite(File.join(game_root, "build", "dev_server", "phone_link.png"), qr.png)
      puts AmberGameKit::Tooling.phone_guide(link, certificates.authority_path), "", qr.terminal_text, ""
    end
    relay_pid = nil
    if AmberGameKit::Tooling.take_flag?(arguments, "--relay")
      raise AmberGameKit::Tooling::Refusal, "config/tooling.json has no serve_command" if Array(config["serve_command"]).empty?
      relay_pid = Process.spawn(*config["serve_command"], chdir: game_root, pgroup: true)
    end
    server = AmberGameKit::Tooling.dev_https_server(web_dir: File.join(game_root, "web"), game: game, port: port, certificates: certificates)
    trap("INT") { server.shutdown }
    trap("TERM") { server.shutdown }
    puts "serving #{File.join(game_root, "web")} at https://localhost:#{port}/#{game}/ and #{link} (TLS 1.3)"
    begin
      server.start
    ensure
      if relay_pid
        Process.kill("TERM", -relay_pid) rescue nil
        Process.wait(relay_pid) rescue nil
      end
    end
  end
end

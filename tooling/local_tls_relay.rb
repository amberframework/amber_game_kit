#!/usr/bin/ruby
# Starts a game's relay on this machine with its TLS 1.3 listener on
# loopback, serving a certificate from the kit's local authority, for a
# co-op playtest that never touches the production relay.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/local_tls_relay.rb [--tls-port 8443] [--plain-port 4232] [--print-only]
#
# The authority and the server certificate are the ones dev_server.rb makes
# (~/.amber_game_kit/dev_certs/, made once; the authority's key never leaves
# that folder). The relay is config/tooling.json serve_command, built
# beforehand, started with:
#   AMBER_TLS_LISTENER_HOST=127.0.0.1 AMBER_TLS_LISTENER_PORT=<tls port>
#   AMBER_TLS_LISTENER_KEY_FILE=<dev_certs>/server.key AMBER_TLS_LISTENER_CERT_FILE=<dev_certs>/server.crt
#   AMBER_SERVER_PORT=<plain port>   (only with --plain-port)
# It prints, and writes to build/local_tls_relay/relay.json, what a playtest
# passes on:
#   relay_url               wss://127.0.0.1:<tls port><base path>ws
#   authority_path          the Mac app's --playtest --relay-trust-anchor PATH
#   chrome_trusted_spki     AMBER_GAME_KIT_CHROME_TRUSTED_SPKI for chrome_pipe.rb
# --print-only prepares the certificates and prints that without starting
# anything. Ctrl-C (or TERM) stops the relay.
require_relative "kit_tooling"
require_relative "dev_server"
require_relative "owned_process_group"
require "base64"
require "fileutils"
require "json"
require "openssl"
require "uri"

module AmberGameKit
  module Tooling
    # What a playtest needs to reach a game's relay on its loopback TLS
    # listener: the relay's environment, its URL and the trust it needs.
    class PlanLocalTlsRelay
      DEFAULT_TLS_PORT = 8443
      LOOPBACK = "127.0.0.1"

      attr_reader :tls_port, :plain_port, :base_path

      def initialize(certificates:, certificate_directory:, game_url:, tls_port: DEFAULT_TLS_PORT, plain_port: nil)
        @certificates = certificates
        @certificate_directory = certificate_directory
        @tls_port = Integer(tls_port)
        @plain_port = plain_port && Integer(plain_port)
        path = URI.parse(game_url.to_s).path.to_s
        raise Refusal, "config/tooling.json url names no game path (such as http://127.0.0.1:4232/my_game/)" if path.empty? || path == "/"
        @base_path = path.end_with?("/") ? path : "#{path}/"
        raise Refusal, "--tls-port must differ from the plain port" if @plain_port && @plain_port == @tls_port
      end

      def relay_url
        "wss://#{LOOPBACK}:#{tls_port}#{base_path}ws"
      end

      def authority_path
        @certificates.authority_path
      end

      # Chrome's --ignore-certificate-errors-spki-list form: base64 of the
      # SHA-256 of the server certificate's SubjectPublicKeyInfo.
      def chrome_trusted_spki
        Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(subject_public_key_info_der(@certificates.server_certificate)))
      end

      def relay_environment
        environment = {
          "AMBER_TLS_LISTENER_HOST" => LOOPBACK,
          "AMBER_TLS_LISTENER_PORT" => tls_port.to_s,
          "AMBER_TLS_LISTENER_KEY_FILE" => File.join(@certificate_directory, "server.key"),
          "AMBER_TLS_LISTENER_CERT_FILE" => File.join(@certificate_directory, "server.crt")
        }
        environment["AMBER_SERVER_PORT"] = plain_port.to_s if plain_port
        environment
      end

      def summary
        { "relay_url" => relay_url, "authority_path" => authority_path, "chrome_trusted_spki" => chrome_trusted_spki,
          "mac_app_arguments" => ["--playtest", "--relay-url", relay_url, "--relay-trust-anchor", authority_path],
          "relay_environment" => relay_environment }
      end

      private

      # tbsCertificate is [version, serial, signature, issuer, validity, subject, subjectPublicKeyInfo, ...].
      def subject_public_key_info_der(certificate)
        to_be_signed = OpenSSL::ASN1.decode(certificate.to_der).value[0]
        to_be_signed.value[6].to_der
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    tls_port = AmberGameKit::Tooling.take_option(arguments, "--tls-port", AmberGameKit::Tooling::PlanLocalTlsRelay::DEFAULT_TLS_PORT)
    plain_port = AmberGameKit::Tooling.take_option(arguments, "--plain-port")
    is_print_only = AmberGameKit::Tooling.take_flag?(arguments, "--print-only")
    raise AmberGameKit::Tooling::Refusal, "unknown arguments: #{arguments.join(" ")}" unless arguments.empty?
    directory = File.expand_path("~/.amber_game_kit/dev_certs")
    certificates = AmberGameKit::Tooling::PrepareDevCertificates.new(
      directory: directory, list_of_addresses: AmberGameKit::Tooling.local_addresses
    ).perform
    plan = AmberGameKit::Tooling::PlanLocalTlsRelay.new(certificates: certificates, certificate_directory: directory,
                                                        game_url: config["url"], tls_port: tls_port, plain_port: plain_port)
    output_dir = File.join(game_root, "build", "local_tls_relay")
    FileUtils.mkdir_p(output_dir)
    File.write(File.join(output_dir, "relay.json"), JSON.pretty_generate(plan.summary) + "\n")
    puts JSON.pretty_generate(plan.summary)
    exit(0) if is_print_only
    raise AmberGameKit::Tooling::Refusal, "config/tooling.json has no serve_command" if Array(config["serve_command"]).empty?
    relay = AmberGameKit::Tooling::OwnedProcessGroup.start(config["serve_command"], environment: plan.relay_environment, chdir: game_root)
    # Ctrl-C or TERM ends the relay's whole group: TERM, the 10 s grace, then KILL.
    status = relay.wait_or_stop_on(%w[INT TERM])
    exit((status && status.exitstatus) || 1)
  end
end

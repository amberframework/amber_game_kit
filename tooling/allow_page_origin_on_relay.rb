# Amber answers a WebSocket handshake with 403 unless its Origin is the
# relay's own (the request's Host, port included) or is listed under
# websockets.allowed_origins in config/environments/<env>.yml, which has no
# AMBER_* variable. A game's page is on 443 and its direct socket goes to the
# TLS listener's port, so a browser's handshake there names another origin.
#
# deploy.rb knows the page's address (config/deploy.json public_url), so it
# lists exactly that origin in the release's production.yml;
# web_socket_transport_check.rb does the same for its local page.
require_relative "kit_tooling"
require "date"
require "uri"
require "yaml"

module AmberGameKit
  module Tooling
    # Adds a `websockets:` section naming page_url's origin to an environment
    # file that has none. A file with its own section stays as written, and is
    # refused when that section leaves the page's origin out. A file the
    # section cannot be added to as text is refused too, before it is written.
    class AllowPageOriginOnRelay
      ANY_ORIGIN = "*".freeze

      def initialize(environment_file:, page_url:)
        @environment_file = environment_file
        @page_url = page_url
      end

      def perform
        raise Refusal, "#{@environment_file} is missing; the relay reads its settings there" unless File.file?(@environment_file)
        text = File.read(@environment_file)
        settings = parse_settings(text)
        unless settings.key?("websockets")
          File.write(@environment_file, add_websockets_section(text, settings))
          return
        end
        section = settings["websockets"] || {}
        raise Refusal, "#{File.basename(@environment_file)} has a websockets section that holds no settings by name" unless section.is_a?(Hash)
        list_of_allowed_origins = Array(section["allowed_origins"])
        return if list_of_allowed_origins.include?(page_origin) || list_of_allowed_origins.include?(ANY_ORIGIN)
        raise Refusal, "#{File.basename(@environment_file)} has a websockets section whose allowed_origins leaves out the game's page, " \
                       "so browsers would get 403 on the TLS port; add #{page_origin.inspect} to it"
      end

      # The page's origin as a browser sends it: lowercase, a port only when
      # it is not the scheme's default, no path.
      def page_origin
        uri = parse_page_url
        raise Refusal, "#{@page_url.inspect} is not a page address such as https://games.example.com/my_game/" unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
        raise Refusal, "#{@page_url.inspect} has a host that ends in a dot, which Amber refuses as an origin; drop the dot" if uri.host.end_with?(".")
        port = uri.port == uri.default_port ? "" : ":#{uri.port}"
        "#{uri.scheme}://#{uri.host.downcase}#{port}"
      end

      private

      # Nil for an address Ruby cannot read (a space, a non-ASCII host, a bad port).
      def parse_page_url
        URI.parse(@page_url.to_s)
      rescue URI::InvalidURIError
        nil
      end

      def parse_settings(text)
        settings = YAML.safe_load(text, permitted_classes: [Date, Time, Symbol], aliases: true) || {}
        return settings if settings.is_a?(Hash)
        raise Refusal, "#{File.basename(@environment_file)} holds no settings by name, so the relay cannot read it"
      rescue Psych::Exception => error
        raise Refusal, "#{File.basename(@environment_file)} is not valid YAML: #{error.message[0, 200]}"
      end

      # The section goes in as text, which keeps the author's comments. A file
      # that ends in `...`, is one `{ }` mapping or indents its top-level keys
      # no longer reads as the same settings plus the section.
      def add_websockets_section(text, settings)
        with_section = "#{text.chomp}\n\n#{websockets_section}"
        expected = settings.merge("websockets" => { "allowed_origins" => [page_origin] })
        is_readable = begin
          parse_settings(with_section) == expected
        rescue Refusal
          false
        end
        return with_section if is_readable
        raise Refusal, "#{File.basename(@environment_file)} is written in a form the websockets section cannot be added to; " \
                       "add websockets.allowed_origins with #{page_origin.inspect} to it yourself"
      end

      def websockets_section
        <<~YAML
          # The game's page, whose browsers open their socket on the TLS port.
          websockets:
            allowed_origins:
              - "#{page_origin}"
        YAML
      end
    end
  end
end

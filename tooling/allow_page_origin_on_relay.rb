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
    # refused when that section leaves the page's origin out.
    class AllowPageOriginOnRelay
      ANY_ORIGIN = "*".freeze

      def initialize(environment_file:, page_url:)
        @environment_file = environment_file
        @page_url = page_url
      end

      def perform
        raise Refusal, "#{@environment_file} is missing; the relay reads its settings there" unless File.file?(@environment_file)
        text = File.read(@environment_file)
        settings = YAML.safe_load(text, permitted_classes: [Date, Time, Symbol], aliases: true) || {}
        unless settings.key?("websockets")
          File.write(@environment_file, "#{text.chomp}\n\n#{websockets_section}")
          return
        end
        list_of_allowed_origins = Array((settings["websockets"] || {})["allowed_origins"])
        return if list_of_allowed_origins.include?(page_origin) || list_of_allowed_origins.include?(ANY_ORIGIN)
        raise Refusal, "#{File.basename(@environment_file)} has a websockets section whose allowed_origins leaves out the game's page, " \
                       "so browsers would get 403 on the TLS port; add #{page_origin.inspect} to it"
      end

      # The page's origin as a browser sends it: lowercase, a port only when
      # it is not the scheme's default, no path.
      def page_origin
        uri = URI.parse(@page_url.to_s)
        raise Refusal, "#{@page_url.inspect} is not a page address such as https://games.example.com/my_game/" unless uri.is_a?(URI::HTTP) && uri.host
        port = uri.port == uri.default_port ? "" : ":#{uri.port}"
        "#{uri.scheme}://#{uri.host.downcase}#{port}"
      end

      private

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

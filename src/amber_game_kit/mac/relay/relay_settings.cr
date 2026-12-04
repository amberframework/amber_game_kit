require "uri"

module AmberGameKit::Mac
  # Where the game's relay lives, compiled into the app by
  # tooling/build_mac_app.rb (design section 5). `host` and `base_path` come
  # from `public_url` (the page's address), never from deploy.json's SSH host
  # or the relay's own path.
  struct RelaySettings
    getter public_url : String
    getter host : String
    getter base_path : String
    # The relay's own TLS 1.3 listener, when the game runs one.
    getter tls_port : Int32?
    getter game_identifier : String
    # Amber's `params.max_websocket_message_bytes`: a larger text is dropped.
    getter max_message_bytes : Int32

    def initialize(*, @public_url : String, @host : String, @base_path : String, @tls_port : Int32?,
                   @game_identifier : String, @max_message_bytes : Int32)
    end

    # Settings whose host and base path are read from *public_url*
    # (`https://agentc.consulting/rally/` gives `agentc.consulting` and `/rally/`).
    def self.from_public_url(*, public_url : String, tls_port : Int32?, game_identifier : String,
                             max_message_bytes : Int32) : self
      uri = URI.parse(public_url)
      path = uri.path
      base_path = path.ends_with?('/') ? path : "#{path}/"
      new(public_url: public_url, host: uri.host || "", base_path: base_path, tls_port: tls_port,
        game_identifier: game_identifier, max_message_bytes: max_message_bytes)
    end
  end
end

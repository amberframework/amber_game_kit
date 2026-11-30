module AmberGameKit::Relay
  # One entry of a phone's RTCPeerConnection `iceServers` list.
  struct IceServer
    include JSON::Serializable

    @[JSON::Field(key: "urls")]
    getter list_of_urls : Array(String)
    getter username : String?
    getter credential : String?

    def initialize(@list_of_urls, @username = nil, @credential = nil)
    end
  end

  # A TURN login for one game, in the shared-secret form TURN servers check
  # (the "TURN REST API" scheme): the username is
  # "<unix expiry seconds>:<game code>" and the credential is
  # Base64(HMAC-SHA1(shared secret, username)).
  struct TurnCredential
    getter username : String
    getter credential : String

    def initialize(@username, @credential)
    end

    def self.mint(shared_secret : String, game_code : String, expires_at : Time) : self
      username = "#{expires_at.to_unix}:#{game_code}"
      new(username, Base64.strict_encode(HmacSha1.digest(shared_secret, username)))
    end
  end

  # What the relay tells a phone about direct connections in its `welcome`.
  struct WebrtcIntroduction
    include JSON::Serializable

    @[JSON::Field(key: "enabled")]
    getter? enabled : Bool
    @[JSON::Field(key: "ice_servers")]
    getter list_of_ice_servers : Array(IceServer)

    def initialize(@enabled, @list_of_ice_servers)
    end

    def self.for_game(settings : WebrtcSettings, game_code : String, now : Time = Time.utc) : self
      list_of_ice_servers = [] of IceServer
      list_of_ice_servers << IceServer.new(settings.list_of_stun_urls) unless settings.list_of_stun_urls.empty?
      if settings.has_turn?
        login = TurnCredential.mint(settings.turn_shared_secret, game_code, now + settings.turn_credential_seconds.seconds)
        list_of_ice_servers << IceServer.new(settings.list_of_turn_urls, login.username, login.credential)
      end
      new(settings.enabled?, list_of_ice_servers)
    end
  end
end

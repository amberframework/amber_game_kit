module AmberGameKit::Relay
  # How phones may talk to each other directly over WebRTC data channels.
  #
  # The defaults are here; a `webrtc:` section in
  # config/environments/<env>.yml overrides them, and so does
  # `AMBER_WEBRTC_<FIELD>` in the environment.
  #
  # The TURN shared secret has one home on the production host, agentc_turn's
  # /etc/agentc-turn/secret.env, which names it `AGENTC_TURN_SHARED_SECRET`.
  # systemd reads that file (as root) into the relay's environment through the
  # deploy/<unit>.service.d/agentc-turn.conf drop-in, and
  # `turn_shared_secret_variable` names the variable to take it from, so the
  # value is never copied into the app's own env file.
  struct WebrtcSettings
    include YAML::Serializable

    Log = ::Log.for(self)

    DEFAULT_TURN_CREDENTIAL_SECONDS = 6 * 60 * 60

    # Phones that are not told otherwise (`?p2p=auto`, the default) try
    # direct data channels only when this is on.
    getter? enabled : Bool = true
    getter list_of_stun_urls : Array(String) = [] of String
    getter list_of_turn_urls : Array(String) = [] of String
    # Shared with the TURN server, which checks each game's credential with
    # it. Empty means the welcome carries no TURN entry. A value given here
    # (or as `AMBER_WEBRTC_TURN_SHARED_SECRET`) wins over
    # `turn_shared_secret_variable`.
    getter turn_shared_secret : String = ""
    # The environment variable that holds the shared secret when
    # `turn_shared_secret` is empty, such as `AGENTC_TURN_SHARED_SECRET`.
    # Empty reads no variable.
    getter turn_shared_secret_variable : String = ""
    # How long a game's TURN credential stays good.
    getter turn_credential_seconds : Int32 = DEFAULT_TURN_CREDENTIAL_SECONDS

    def initialize(@enabled = true, @list_of_stun_urls = [] of String, @list_of_turn_urls = [] of String,
                   @turn_shared_secret = "", @turn_credential_seconds = DEFAULT_TURN_CREDENTIAL_SECONDS,
                   @turn_shared_secret_variable = "")
      take_turn_shared_secret_from_environment
    end

    def has_turn? : Bool
      !turn_shared_secret.empty? && !list_of_turn_urls.empty?
    end

    # Runs once the section has been read from YAML.
    protected def after_initialize : Nil
      take_turn_shared_secret_from_environment
    end

    # Fills an empty secret from the variable `turn_shared_secret_variable`
    # names. A named variable that is unset or empty leaves TURN off (phones
    # that cannot connect directly stay on the relay WebSocket) and logs a
    # warning naming the variable, never a value.
    private def take_turn_shared_secret_from_environment : Nil
      return unless @turn_shared_secret.empty?
      variable = @turn_shared_secret_variable
      return if variable.empty?

      secret = ENV[variable]? || ""
      if secret.empty?
        Log.warn { "#{variable} is not set, so phones get no TURN entry" }
      else
        @turn_shared_secret = secret
      end
    end
  end
end

# Server side of the Amber Game Kit: the relay base a game's thin Amber V2
# relay requires (`require "amber_game_kit/relay"`). It requires Amber, which
# the game's relay/shard.lock pins; the rules side (`amber_game_kit`) never
# does.
require "amber"
require "amber/tls"
require "crystal/digest/sha1"
require "./relay/error"
require "./relay/*"

module AmberGameKit::Relay
  class RegistryNotInstalled < Error
  end

  # Written once at boot by `install`, before any socket opens; read after.
  @@registry : Registry? = nil

  # Registers the kit's settings types with Amber under the section keys the
  # games already use, so every `AMBER_GAME_LIMITS_*`, `AMBER_TLS_LISTENER_*`,
  # `AMBER_WEBRTC_*`, `AMBER_GAME_COST_*` and `AMBER_CLIENT_ADDRESS_*`
  # variable keeps working. A game calls it from
  # relay/config/initializers/game_kit.cr, before anything reads settings.
  def self.register_settings : Nil
    Amber::Configuration.register(:game_limits, GameLimits)
    Amber::Configuration.register(:tls_listener, TlsListenerSettings)
    Amber::Configuration.register(:webrtc, WebrtcSettings)
    Amber::Configuration.register(:game_cost, GameCost)
    Amber::Configuration.register(:client_address, ClientAddressRules)
  end

  # Makes *registry* the one `GameSocket` uses. Call once at boot.
  def self.install(registry : Registry) : Registry
    @@registry = registry
  end

  def self.registry : Registry
    @@registry || raise RegistryNotInstalled.new("call AmberGameKit::Relay.install(registry) at boot, before serving")
  end

  # Starts housekeeping and serves: on the plain listener and, when
  # `tls_listener:` names a port, a key and a certificate, the TLS 1.3
  # listener beside it.
  def self.serve(registry : Registry = self.registry) : Nil
    registry.start_housekeeping
    tls_listener = Amber.settings.custom(:tls_listener, TlsListenerSettings)
    if tls_listener.enabled?
      ServeOnPlainAndTlsListeners.new(Amber::Server.instance, tls_listener, registry).perform
    else
      Amber::Server.start
    end
  end
end

require "crypto/subtle"

module AmberGameKit::Relay
  # Proof that a phone held one player's seat in one world. Stateless: the
  # token is the expiry (Unix seconds) and an HMAC-SHA1 of the
  # `world_identifier`, the player id and that expiry, under a key derived
  # from `server.secret_key_base`, so the relay checks it after a restart
  # with nothing stored. It names the world, not the room code, so it still
  # holds when the world reopens under a new code. The phone keeps it in its
  # `tokens` store beside the save.
  struct SeatToken
    PURPOSE = "amber_game_kit seat token v1"

    getter secret : String

    def initialize(secret_key_base : String)
      @secret = secret_key_base.empty? ? "" : HmacSha1.digest(secret_key_base, PURPOSE).hexstring
    end

    def enabled? : Bool
      !secret.empty?
    end

    # The token for *player_id* in *world_identifier*, good until
    # *expires_at*; empty when no secret is set or the world has no id.
    def issue(world_identifier : String, player_id : String, expires_at : Time) : String
      return "" unless enabled? && !world_identifier.empty?
      expiry = expires_at.to_unix
      "#{expiry}.#{signature(world_identifier, player_id, expiry)}"
    end

    def valid?(token : String, world_identifier : String, player_id : String, now : Time = Time.utc) : Bool
      return false unless enabled? && !world_identifier.empty?
      expiry_text, separator, signature_text = token.partition('.')
      return false if separator.empty?
      expiry = expiry_text.to_i64?
      return false unless expiry && now.to_unix < expiry
      Crypto::Subtle.constant_time_compare(signature(world_identifier, player_id, expiry), signature_text)
    end

    private def signature(world_identifier : String, player_id : String, expiry : Int64) : String
      HmacSha1.digest(secret, "#{world_identifier.bytesize}:#{world_identifier}.#{player_id.bytesize}:#{player_id}.#{expiry}").hexstring
    end
  end
end

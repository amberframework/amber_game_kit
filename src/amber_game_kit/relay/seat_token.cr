require "crypto/subtle"

module AmberGameKit::Relay
  # Proof that a phone held one player's seat in one room. Stateless: the
  # token is the expiry (Unix seconds) and an HMAC-SHA1 of the room code, the
  # `world_identifier`, the player id and that expiry, under a key derived
  # from `server.secret_key_base`, so the relay checks it after a restart
  # with nothing stored. It names the room code as well as the world, the
  # same binding `ReopenToken` uses: a phone chooses its world id and player
  # id and the relay tells every phone in a room both, but a fresh room's
  # code is the relay's choice and reopening a code needs that code's reopen
  # token, so a token minted in one room never proves a seat in another. A
  # world reopened under a new code issues fresh seat tokens to the players
  # who come back to it. The phone keeps its token in its `tokens` store
  # beside the save.
  struct SeatToken
    # Keeps seat tokens apart from any other use of the secret. v2 binds the
    # room code; a v1 token (world and player only) never verifies.
    PURPOSE = "amber_game_kit seat token v2"

    # The expiry as the relay writes it: Unix seconds, no sign or leading zero.
    EXPIRY_PATTERN = /\A[1-9][0-9]{0,18}\z/

    getter secret : String

    def initialize(secret_key_base : String)
      @secret = secret_key_base.empty? ? "" : HmacSha1.digest(secret_key_base, PURPOSE).hexstring
    end

    def enabled? : Bool
      !secret.empty?
    end

    # The token for *player_id* in room *code* holding *world_identifier*,
    # good until *expires_at*; empty when no secret is set or the world has
    # no id.
    def issue(code : String, world_identifier : String, player_id : String, expires_at : Time) : String
      return "" unless enabled? && !world_identifier.empty?
      expiry = expires_at.to_unix
      "#{expiry}.#{signature(code, world_identifier, player_id, expiry)}"
    end

    # True when *token* was issued for *player_id* in room *code* holding
    # *world_identifier* and *now* is before its expiry.
    def valid?(token : String, code : String, world_identifier : String, player_id : String, now : Time = Time.utc) : Bool
      return false unless enabled? && !world_identifier.empty?
      expiry_text, separator, signature_text = token.partition('.')
      return false if separator.empty?
      # Plain digits only, so each token has exactly one spelling.
      return false unless EXPIRY_PATTERN.matches?(expiry_text)
      expiry = expiry_text.to_i64?
      return false unless expiry && now.to_unix < expiry
      Crypto::Subtle.constant_time_compare(signature(code, world_identifier, player_id, expiry), signature_text)
    end

    # Each field is length-prefixed, so no two (code, world, player) triples sign alike.
    private def signature(code : String, world_identifier : String, player_id : String, expiry : Int64) : String
      HmacSha1.digest(secret, "#{code.bytesize}:#{code}.#{world_identifier.bytesize}:#{world_identifier}.#{player_id.bytesize}:#{player_id}.#{expiry}").hexstring
    end
  end
end

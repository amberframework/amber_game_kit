require "crypto/subtle"

module AmberGameKit::Relay
  # Proof that a phone hosted a room, so it may reopen that room under the
  # same code after every screen left or the relay restarted.
  #
  # A token is the expiry (Unix seconds) and an HMAC-SHA1 of the room code,
  # the `world_identifier` and that expiry, under a key derived from the
  # relay's `server.secret_key_base` (which outlives a restart). Only the
  # current host holds one: the relay issues it at open, at handoff and
  # every `GameLimits#reopen_token_reissue_minutes` while the room is open.
  struct ReopenToken
    # Keeps reopen tokens apart from any other use of the secret.
    PURPOSE = "amber_game_kit reopen token v1"

    # The expiry as the relay writes it: Unix seconds, no sign or leading zero.
    EXPIRY_PATTERN = /\A[1-9][0-9]{0,18}\z/

    getter secret : String

    def initialize(secret_key_base : String)
      @secret = secret_key_base.empty? ? "" : HmacSha1.digest(secret_key_base, PURPOSE).hexstring
    end

    # False when no secret is set: then no room can be reopened by token.
    def enabled? : Bool
      !secret.empty?
    end

    # The token for *code* and *world_identifier*, good until *expires_at*;
    # empty when no secret is set.
    def issue(code : String, world_identifier : String, expires_at : Time) : String
      return "" unless enabled?
      expiry = expires_at.to_unix
      "#{expiry}.#{signature(code, world_identifier, expiry)}"
    end

    # True when *token* was issued for *code* and *world_identifier* and
    # *now* is before its expiry.
    def valid?(token : String, code : String, world_identifier : String, now : Time = Time.utc) : Bool
      return false unless enabled?
      expiry_text, separator, signature_text = token.partition('.')
      return false if separator.empty?
      # Plain digits only, so each token has exactly one spelling.
      return false unless EXPIRY_PATTERN.matches?(expiry_text)
      expiry = expiry_text.to_i64?
      return false unless expiry && now.to_unix < expiry
      Crypto::Subtle.constant_time_compare(signature(code, world_identifier, expiry), signature_text)
    end

    # Each field is length-prefixed, so no two (code, world) pairs sign alike.
    private def signature(code : String, world_identifier : String, expiry : Int64) : String
      HmacSha1.digest(secret, "#{code.bytesize}:#{code}.#{world_identifier.bytesize}:#{world_identifier}.#{expiry}").hexstring
    end
  end
end

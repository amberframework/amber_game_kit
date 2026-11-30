require "crystal/digest/sha1"

module AmberGameKit::Relay
  # HMAC-SHA1 (RFC 2104) over the standard library's pure-Crystal SHA-1, so
  # the static Linux relay mints TURN credentials without linking OpenSSL.
  module HmacSha1
    BLOCK_SIZE = 64

    def self.digest(key : String, message : String) : Bytes
      key_block = Bytes.new(BLOCK_SIZE)
      key_bytes = key.to_slice
      key_bytes = ::Crystal::Digest::SHA1.digest(key_bytes).to_slice if key_bytes.size > BLOCK_SIZE
      key_bytes.copy_to(key_block)

      inner = ::Crystal::Digest::SHA1.new
      inner.update(key_block.map { |byte| byte ^ 0x36_u8 })
      inner.update(message.to_slice)
      outer = ::Crystal::Digest::SHA1.new
      outer.update(key_block.map { |byte| byte ^ 0x5c_u8 })
      outer.update(inner.final)
      outer.final
    end
  end
end

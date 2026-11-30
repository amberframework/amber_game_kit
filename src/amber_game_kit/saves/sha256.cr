module AmberGameKit::Saves
  # SHA-256 (FIPS 180-4) in plain Crystal, so the rules build (compiled with
  # -Dwithout_openssl) can check save digests. Lifted from Quest's relay.
  module Sha256
    ROUND_CONSTANTS = StaticArray[
      0x428a2f98_u32, 0x71374491_u32, 0xb5c0fbcf_u32, 0xe9b5dba5_u32, 0x3956c25b_u32, 0x59f111f1_u32, 0x923f82a4_u32, 0xab1c5ed5_u32,
      0xd807aa98_u32, 0x12835b01_u32, 0x243185be_u32, 0x550c7dc3_u32, 0x72be5d74_u32, 0x80deb1fe_u32, 0x9bdc06a7_u32, 0xc19bf174_u32,
      0xe49b69c1_u32, 0xefbe4786_u32, 0x0fc19dc6_u32, 0x240ca1cc_u32, 0x2de92c6f_u32, 0x4a7484aa_u32, 0x5cb0a9dc_u32, 0x76f988da_u32,
      0x983e5152_u32, 0xa831c66d_u32, 0xb00327c8_u32, 0xbf597fc7_u32, 0xc6e00bf3_u32, 0xd5a79147_u32, 0x06ca6351_u32, 0x14292967_u32,
      0x27b70a85_u32, 0x2e1b2138_u32, 0x4d2c6dfc_u32, 0x53380d13_u32, 0x650a7354_u32, 0x766a0abb_u32, 0x81c2c92e_u32, 0x92722c85_u32,
      0xa2bfe8a1_u32, 0xa81a664b_u32, 0xc24b8b70_u32, 0xc76c51a3_u32, 0xd192e819_u32, 0xd6990624_u32, 0xf40e3585_u32, 0x106aa070_u32,
      0x19a4c116_u32, 0x1e376c08_u32, 0x2748774c_u32, 0x34b0bcb5_u32, 0x391c0cb3_u32, 0x4ed8aa4a_u32, 0x5b9cca4f_u32, 0x682e6ff3_u32,
      0x748f82ee_u32, 0x78a5636f_u32, 0x84c87814_u32, 0x8cc70208_u32, 0x90befffa_u32, 0xa4506ceb_u32, 0xbef9a3f7_u32, 0xc67178f2_u32,
    ]
    INITIAL_HASH = StaticArray[
      0x6a09e667_u32, 0xbb67ae85_u32, 0x3c6ef372_u32, 0xa54ff53a_u32, 0x510e527f_u32, 0x9b05688c_u32, 0x1f83d9ab_u32, 0x5be0cd19_u32,
    ]

    # The digest as 64 lowercase hex characters.
    def self.hexdigest(message : String) : String
      digest(message.to_slice).hexstring
    end

    def self.digest(message : Bytes) : Bytes
      hash = INITIAL_HASH
      padded_size = ((message.size + 8) // 64 + 1) * 64
      padded = Bytes.new(padded_size)
      message.copy_to(padded)
      padded[message.size] = 0x80_u8
      bit_length = message.size.to_u64 * 8
      8.times { |index| padded[padded_size - 1 - index] = (bit_length >> (index * 8)).to_u8! }

      schedule = StaticArray(UInt32, 64).new(0_u32)
      (padded_size // 64).times do |block|
        offset = block * 64
        16.times do |index|
          at = offset + index * 4
          schedule[index] = (padded[at].to_u32 << 24) | (padded[at + 1].to_u32 << 16) | (padded[at + 2].to_u32 << 8) | padded[at + 3].to_u32
        end
        (16...64).each do |index|
          before = schedule[index - 15]
          two_before = schedule[index - 2]
          small_sigma0 = before.rotate_right(7) ^ before.rotate_right(18) ^ (before >> 3)
          small_sigma1 = two_before.rotate_right(17) ^ two_before.rotate_right(19) ^ (two_before >> 10)
          schedule[index] = schedule[index - 16] &+ small_sigma0 &+ schedule[index - 7] &+ small_sigma1
        end

        a, b, c, d, e, f, g, h = hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7]
        64.times do |index|
          big_sigma1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25)
          choice = (e & f) ^ (~e & g)
          temporary1 = h &+ big_sigma1 &+ choice &+ ROUND_CONSTANTS[index] &+ schedule[index]
          big_sigma0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22)
          majority = (a & b) ^ (a & c) ^ (b & c)
          temporary2 = big_sigma0 &+ majority
          h, g, f, e, d, c, b, a = g, f, e, d &+ temporary1, c, b, a, temporary1 &+ temporary2
        end
        hash[0] &+= a
        hash[1] &+= b
        hash[2] &+= c
        hash[3] &+= d
        hash[4] &+= e
        hash[5] &+= f
        hash[6] &+= g
        hash[7] &+= h
      end

      result = Bytes.new(32)
      8.times do |word|
        4.times { |byte| result[word * 4 + byte] = (hash[word] >> (24 - byte * 8)).to_u8! }
      end
      result
    end
  end
end

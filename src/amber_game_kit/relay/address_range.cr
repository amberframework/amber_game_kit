module AmberGameKit::Relay
  # One IPv4 or IPv6 range in CIDR form ("173.245.48.0/20", "2400:cb00::/32"),
  # or one address (a range of one). Cloudflare's edge ranges and the
  # fail2ban block list are both read into these, and `network_key_for`
  # names the network a visitor counts under for `VisitorLimits`.
  struct AddressRange
    class Unreadable < Error
    end

    getter list_of_network_bytes : Array(UInt8)
    getter prefix_length : Int32

    def initialize(@list_of_network_bytes : Array(UInt8), @prefix_length : Int32)
    end

    # Raises `Unreadable` for text that is not an address or a CIDR range.
    def self.parse(text : String) : self
      parse?(text) || raise Unreadable.new("not an IP address or CIDR range: #{text.inspect}")
    end

    # Nil for text that is not an address or a CIDR range.
    def self.parse?(text : String) : self?
      address_text, separator, length_text = text.strip.partition('/')
      list_of_bytes = bytes_of(address_text)
      return nil unless list_of_bytes
      bit_count = list_of_bytes.size * 8
      prefix_length = separator.empty? ? bit_count : length_text.to_i?
      return nil unless prefix_length && 0 <= prefix_length <= bit_count
      new(list_of_bytes, prefix_length)
    end

    # The address's bytes (4 for IPv4, 16 for IPv6), or nil when *text* is
    # not an address. An IPv4-mapped IPv6 address reads as its IPv4 bytes.
    def self.bytes_of(text : String) : Array(UInt8)?
      if v4_fields = Socket::IPAddress.parse_v4_fields?(text)
        return v4_fields.to_a
      end
      v6_fields = Socket::IPAddress.parse_v6_fields?(text)
      return nil unless v6_fields
      list_of_bytes = v6_fields.to_a.flat_map { |field| [(field >> 8).to_u8, (field & 0xff).to_u8] }
      is_v4_mapped = list_of_bytes[0, 10].all?(&.zero?) && list_of_bytes[10] == 0xff && list_of_bytes[11] == 0xff
      is_v4_mapped ? list_of_bytes[12, 4] : list_of_bytes
    end

    # The key every per-network limit counts under. One home with IPv6 holds
    # a whole prefix (a /64 at least), so an IPv6 address counts as its first
    # *ipv6_prefix_length* bits, written as `2001:db8:1:2::/64`. IPv4 and
    # IPv4-mapped addresses count whole. Text that is not an address (such as
    # "unknown") is its own key.
    def self.network_key_for(address : String, ipv6_prefix_length : Int32) : String
      list_of_bytes = bytes_of(address)
      return address unless list_of_bytes
      return list_of_bytes.join('.') if list_of_bytes.size == 4
      prefix_length = ipv6_prefix_length.clamp(1, 128)
      masked = masked_bytes(list_of_bytes, prefix_length)
      group_count = (prefix_length + 15) // 16
      list_of_groups = (0...group_count).map { |index| ((masked[index * 2].to_u16 << 8) | masked[index * 2 + 1]).to_s(16) }
      suffix = group_count < 8 ? "::" : ""
      "#{list_of_groups.join(':')}#{suffix}/#{prefix_length}"
    end

    # True when *address* (text) lies inside this range.
    def includes?(address : String) : Bool
      list_of_bytes = AddressRange.bytes_of(address)
      return false unless list_of_bytes && list_of_bytes.size == list_of_network_bytes.size
      AddressRange.masked_bytes(list_of_bytes, prefix_length) == AddressRange.masked_bytes(list_of_network_bytes, prefix_length)
    end

    # *list_of_bytes* with every bit past *prefix_length* cleared.
    protected def self.masked_bytes(list_of_bytes : Array(UInt8), prefix_length : Int32) : Array(UInt8)
      list_of_bytes.map_with_index do |byte, index|
        kept_bits = (prefix_length - index * 8).clamp(0, 8)
        kept_bits.zero? ? 0_u8 : byte & (0xff_u8 << (8 - kept_bits))
      end
    end
  end
end

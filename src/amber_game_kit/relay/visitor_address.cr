module AmberGameKit::Relay
  # Who a request on the TLS listener really came from. Cloudflare connects
  # from its edge and names the visitor in `Cf-Connecting-Ip`; that header is
  # trusted only when the connection's peer is in Cloudflare's published
  # ranges (the list ufw opens the TLS port to). Any other
  # peer is the visitor itself, whatever header it sends.
  struct VisitorAddress
    HEADER = "Cf-Connecting-Ip"

    getter list_of_trusted_ranges : Array(AddressRange)

    def initialize(@list_of_trusted_ranges : Array(AddressRange))
    end

    # Reads the ranges from *path*, one CIDR range a line ("#" starts a
    # comment). An empty path trusts no peer.
    def self.from_file(path : String) : self
      return new([] of AddressRange) if path.empty?
      list_of_ranges = File.read_lines(path).compact_map do |line|
        text = line.partition('#').first.strip
        AddressRange.parse(text) unless text.empty?
      end
      new(list_of_ranges)
    end

    # The visitor's address for a connection from *peer_address* carrying
    # *header_value* in `Cf-Connecting-Ip`.
    def visitor_for(peer_address : String, header_value : String?) : String
      return peer_address unless header_value && trusted_peer?(peer_address)
      claimed = header_value.strip
      AddressRange.bytes_of(claimed) ? claimed : peer_address
    end

    def trusted_peer?(peer_address : String) : Bool
      list_of_trusted_ranges.any?(&.includes?(peer_address))
    end
  end
end

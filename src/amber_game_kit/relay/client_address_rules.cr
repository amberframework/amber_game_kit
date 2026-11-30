module AmberGameKit::Relay
  # Which proxies may name the visitor's address for the per-network limits
  # (`VisitorLimits`).
  #
  # In production every connection arrives from Caddy on loopback. Caddy
  # resolves the visitor as `{client_ip}` (its `trusted_proxies` are
  # Cloudflare's ranges and `client_ip_headers` is `Cf-Connecting-Ip`) and
  # sets `proxy_address_header` to it; the relay believes that header only
  # from a loopback peer. A peer inside Cloudflare's published ranges may name
  # the visitor with `CF-Connecting-IP`. Any other peer is the visitor.
  #
  # A `client_address:` section in config/environments/<env>.yml overrides
  # these defaults; each game names its own header, matching its Caddy block.
  struct ClientAddressRules
    include YAML::Serializable

    DEFAULT_IPV6_PREFIX_LENGTH = 64

    getter proxy_address_header : String = "X-Game-Client-Address"
    # How many leading bits of an IPv6 address name one visitor: providers
    # hand each customer a /64 (some a /56), so every address inside it is the
    # same visitor to the per-network limits.
    getter ipv6_prefix_length : Int32 = DEFAULT_IPV6_PREFIX_LENGTH
    # Pinned copy of Cloudflare's published ranges.
    getter cloudflare_ranges_source : String = "https://www.cloudflare.com/ips-v4 and https://www.cloudflare.com/ips-v6 (listed at https://www.cloudflare.com/ips/)"
    getter cloudflare_ranges_fetched_on : String = "2026-11-27"
    getter list_of_cloudflare_ranges : Array(String) = %w[
      173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
      108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17
      162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22
      2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32
      2a06:98c0::/29 2c0f:f248::/32
    ]

    def initialize(@proxy_address_header = "X-Game-Client-Address", @ipv6_prefix_length = DEFAULT_IPV6_PREFIX_LENGTH)
    end

    # Parses the ranges; callers keep the result rather than parse per connection.
    def list_of_cloudflare_address_ranges : Array(AddressRange)
      list_of_cloudflare_ranges.compact_map { |text| AddressRange.parse?(text) }
    end
  end

  # The visitor's address for one connection, by `ClientAddressRules`.
  class ResolveClientAddress
    LIST_OF_LOOPBACK_ADDRESSES = ["127.0.0.1", "::1"]
    CLOUDFLARE_HEADER          = "CF-Connecting-IP"

    # The visitor's address for *request* (a socket's upgrade or a page).
    def self.of_request(request : HTTP::Request, rules : ClientAddressRules, list_of_cloudflare_address_ranges : Array(AddressRange)) : String
      peer = request.remote_address
      peer_address = peer.is_a?(Socket::IPAddress) ? peer.address : "unknown"
      new(peer_address, request.headers, rules.proxy_address_header, list_of_cloudflare_address_ranges).perform
    end

    def initialize(@peer_address : String, @headers : HTTP::Headers, @proxy_address_header : String,
                   @list_of_cloudflare_address_ranges : Array(AddressRange))
    end

    def perform : String
      if peer_is_loopback?
        if named_address = address_in_header(@proxy_address_header)
          return named_address
        end
      end
      if peer_is_cloudflare?
        if named_address = address_in_header(CLOUDFLARE_HEADER)
          return named_address
        end
      end
      @peer_address
    end

    private def peer_is_loopback? : Bool
      LIST_OF_LOOPBACK_ADDRESSES.includes?(@peer_address)
    end

    private def peer_is_cloudflare? : Bool
      @list_of_cloudflare_address_ranges.any?(&.includes?(@peer_address))
    end

    # The header's value when it is one well-formed address.
    private def address_in_header(header_name : String) : String?
      header_value = @headers[header_name]?
      return nil unless header_value
      candidate = header_value.strip
      AddressRange.bytes_of(candidate) ? candidate : nil
    end
  end
end

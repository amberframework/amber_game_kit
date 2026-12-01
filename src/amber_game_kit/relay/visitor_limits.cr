module AmberGameKit::Relay
  # Per-network caps on what visitors may do, so one home cannot fill the
  # relay or sweep room codes. A network is an IPv4 address or an IPv6
  # prefix (`ClientAddressRules#ipv6_prefix_length`, a /64 by default),
  # because one home holds a whole IPv6 prefix.
  #
  # Per network: open connections (`GameLimits#max_connections_per_network`),
  # rooms opened per hour, and distinct wrong join codes per hour (20 by
  # default). A code the network already missed counts once, so a screen that
  # waits on one code and retries is never turned away. Over every network
  # together, distinct misses are capped per hour too
  # (`GameLimits#max_wrong_join_codes_per_hour`), so many IPv6 prefixes
  # cannot sweep the codes between them.
  #
  # Not synchronized on its own: the registry calls it under its lock.
  class VisitorLimits
    WINDOW = 1.hour

    getter game_limits : GameLimits
    getter ipv6_prefix_length : Int32
    @connection_count_by_network_key = Hash(String, Int32).new(0)
    @list_of_room_opened_at_by_network_key = {} of String => Array(Time::Instant)
    @missed_at_by_code_by_network_key = {} of String => Hash(String, Time::Instant)
    @list_of_relay_wide_missed_at = [] of Time::Instant

    def initialize(@game_limits : GameLimits, @ipv6_prefix_length : Int32 = ClientAddressRules::DEFAULT_IPV6_PREFIX_LENGTH)
    end

    def network_key_for(address : String) : String
      AddressRange.network_key_for(address, ipv6_prefix_length)
    end

    # Counts one more open connection for *network_key*; false when it
    # already holds its share.
    def admit_connection?(network_key : String) : Bool
      return false if @connection_count_by_network_key[network_key] >= game_limits.max_connections_per_network
      @connection_count_by_network_key[network_key] += 1
      true
    end

    def release_connection(network_key : String) : Nil
      count = @connection_count_by_network_key[network_key]
      return unless count.positive?
      count == 1 ? @connection_count_by_network_key.delete(network_key) : (@connection_count_by_network_key[network_key] = count - 1)
    end

    def connection_count_for(network_key : String) : Int32
      @connection_count_by_network_key[network_key]
    end

    def may_open_a_room?(network_key : String, now : Time::Instant) : Bool
      list_of_opened_at = recent_rooms_opened(network_key, now)
      list_of_opened_at.size < game_limits.max_new_rooms_per_network_per_hour
    end

    def note_room_opened(network_key : String, now : Time::Instant) : Nil
      recent_rooms_opened(network_key, now) << now
    end

    def may_try_a_join_code?(network_key : String, code : String, now : Time::Instant) : Bool
      missed_at_by_code = recent_misses(network_key, now)
      missed_at_by_code.has_key?(code) || missed_at_by_code.size < game_limits.max_wrong_join_codes_per_network_per_hour
    end

    # False when every network together has named its share of new wrong
    # codes this hour; a code *network_key* already missed still may retry.
    def relay_wide_miss_allowed?(network_key : String, code : String, now : Time::Instant) : Bool
      return true if recent_misses(network_key, now).has_key?(code)
      recent_relay_wide_misses(now).size < game_limits.max_wrong_join_codes_per_hour
    end

    def note_wrong_join_code(network_key : String, code : String, now : Time::Instant) : Nil
      missed_at_by_code = recent_misses(network_key, now)
      recent_relay_wide_misses(now) << now unless missed_at_by_code.has_key?(code)
      missed_at_by_code[code] = now
    end

    # Lets go of networks with nothing open and nothing in the last hour.
    def forget_quiet_networks(now : Time::Instant) : Nil
      @list_of_room_opened_at_by_network_key.reject! do |network_key, list_of_opened_at|
        list_of_opened_at.reject! { |opened_at| now - opened_at >= WINDOW }
        list_of_opened_at.empty?
      end
      @missed_at_by_code_by_network_key.reject! do |network_key, missed_at_by_code|
        missed_at_by_code.reject! { |_, missed_at| now - missed_at >= WINDOW }
        missed_at_by_code.empty?
      end
    end

    private def recent_rooms_opened(network_key : String, now : Time::Instant) : Array(Time::Instant)
      list_of_opened_at = @list_of_room_opened_at_by_network_key[network_key] ||= [] of Time::Instant
      list_of_opened_at.reject! { |opened_at| now - opened_at >= WINDOW }
      list_of_opened_at
    end

    private def recent_relay_wide_misses(now : Time::Instant) : Array(Time::Instant)
      @list_of_relay_wide_missed_at.reject! { |missed_at| now - missed_at >= WINDOW }
      @list_of_relay_wide_missed_at
    end

    private def recent_misses(network_key : String, now : Time::Instant) : Hash(String, Time::Instant)
      missed_at_by_code = @missed_at_by_code_by_network_key[network_key] ||= {} of String => Time::Instant
      missed_at_by_code.reject! { |_, missed_at| now - missed_at >= WINDOW }
      missed_at_by_code
    end
  end
end

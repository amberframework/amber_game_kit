require "./spec_helper"

include AmberGameKit::Relay

describe AddressRange do
  describe ".network_key_for" do
    it "groups every IPv6 address in one /64 under one key" do
      first = AddressRange.network_key_for("2001:db8:1:2:aaaa::1", 64)
      second = AddressRange.network_key_for("2001:db8:1:2:ffff:ffff:ffff:ffff", 64)
      first.should eq("2001:db8:1:2::/64")
      second.should eq(first)
      AddressRange.network_key_for("2001:db8:1:3::1", 64).should_not eq(first)
    end

    it "counts IPv4 and IPv4-mapped addresses whole" do
      AddressRange.network_key_for("192.0.2.7", 64).should eq("192.0.2.7")
      AddressRange.network_key_for("::ffff:192.0.2.7", 64).should eq("192.0.2.7")
    end

    it "keeps text that is not an address as its own key" do
      AddressRange.network_key_for("unknown", 64).should eq("unknown")
    end
  end

  describe "#includes?" do
    it "matches addresses inside a CIDR range" do
      range = AddressRange.parse("173.245.48.0/20")
      range.includes?("173.245.63.255").should be_true
      range.includes?("173.245.64.0").should be_false
      AddressRange.parse("2400:cb00::/32").includes?("2400:cb00:1::5").should be_true
    end

    it "raises Unreadable for text that is not a range" do
      expect_raises(AddressRange::Unreadable) { AddressRange.parse("not-an-address") }
      AddressRange.parse?("10.0.0.0/33").should be_nil
    end
  end
end

describe ResolveClientAddress do
  ranges = ClientAddressRules.new.list_of_cloudflare_address_ranges

  it "believes the proxy header only from loopback" do
    headers = HTTP::Headers{"X-Game-Client-Address" => "2001:db8::9"}
    ResolveClientAddress.new("127.0.0.1", headers, "X-Game-Client-Address", ranges).perform.should eq("2001:db8::9")
    ResolveClientAddress.new("198.51.100.4", headers, "X-Game-Client-Address", ranges).perform.should eq("198.51.100.4")
  end

  it "believes CF-Connecting-IP only from a Cloudflare edge address" do
    headers = HTTP::Headers{"CF-Connecting-IP" => "203.0.113.9"}
    ResolveClientAddress.new("173.245.48.1", headers, "X-Game-Client-Address", ranges).perform.should eq("203.0.113.9")
    ResolveClientAddress.new("198.51.100.4", headers, "X-Game-Client-Address", ranges).perform.should eq("198.51.100.4")
  end
end

describe VisitorLimits do
  it "caps distinct wrong join codes per network per hour, counting a retried code once" do
    limits = VisitorLimits.new(GameLimits.new(max_wrong_join_codes_per_network_per_hour: 20))
    now = Time.instant
    20.times { |index| limits.note_wrong_join_code("net", "C#{index}", now) }
    limits.may_try_a_join_code?("net", "NEW", now).should be_false
    limits.may_try_a_join_code?("net", "C3", now).should be_true
    limits.may_try_a_join_code?("other", "NEW", now).should be_true
    limits.may_try_a_join_code?("net", "NEW", now + 1.hour).should be_true
  end

  it "caps distinct wrong join codes over every network together, letting a network retry a code it missed" do
    limits = VisitorLimits.new(GameLimits.new(max_wrong_join_codes_per_hour: 200))
    now = Time.instant
    200.times { |index| limits.note_wrong_join_code("net#{index}", "C#{index}", now) }
    limits.relay_wide_miss_allowed?("net200", "NEW", now).should be_false
    limits.relay_wide_miss_allowed?("net7", "C7", now).should be_true
    limits.relay_wide_miss_allowed?("net200", "NEW", now + 1.hour).should be_true
  end

  it "caps open connections per network" do
    limits = VisitorLimits.new(GameLimits.new(max_connections_per_network: 2))
    2.times { limits.admit_connection?("net").should be_true }
    limits.admit_connection?("net").should be_false
    limits.release_connection("net")
    limits.admit_connection?("net").should be_true
  end
end

describe Registry do
  describe "wrong join codes" do
    it "answers try-again-later past the relay-wide miss cap, and still joins a code that has a room" do
      registry = spec_registry(GameLimits.new(max_wrong_join_codes_per_hour: 3))
      code, _phones = open_room_with_guests(registry, 0)
      now = Time.instant
      list_of_letters = Registry::CODE_LETTERS.chars.reject { |letter| letter == code[0] }
      3.times do |index|
        socket, io = memory_socket
        registry.admit_connection(socket, "2001:db8:#{index + 1}::1")
        registry.handle(Envelope.new("join", "#{list_of_letters[index]}ZZZ", "p#{index}"), socket, now)
        sent_envelopes(io).first.kind.should eq("no_room")
      end
      socket, io = memory_socket
      registry.admit_connection(socket, "2001:db8:99::1")
      registry.handle(Envelope.new("join", "#{list_of_letters[5]}ZZZ", "late"), socket, now)
      reply = sent_envelopes(io).first
      reply.kind.should eq("full")
      reply.body.should eq(Registry::TRY_AGAIN_IN_A_FEW_MINUTES)

      friend, friend_io = memory_socket
      registry.admit_connection(friend, "2001:db8:98::1")
      registry.handle(Envelope.new("join", code, "friend"), friend, now)
      sent_envelopes(friend_io).first.kind.should eq("welcome")
    end

    it "turns a network away after 20 wrong codes in an hour, the whole IPv6 /64 as one network" do
      registry = spec_registry
      now = Time.instant
      list_of_letters = Registry::CODE_LETTERS.chars
      20.times do |index|
        socket, _io = memory_socket
        registry.admit_connection(socket, "2001:db8:5:6::#{index + 1}").should be_true
        code = "#{list_of_letters[index]}BBB"
        registry.handle(Envelope.new("join", code, "p#{index}"), socket, now)
        registry.release(socket, now)
      end
      socket, io = memory_socket
      registry.admit_connection(socket, "2001:db8:5:6:ffff::1")
      registry.handle(Envelope.new("join", "CCCC", "late"), socket, now)
      reply = sent_envelopes(io).first
      reply.kind.should eq("full")
      reply.body.should eq(Registry::TOO_MANY_WRONG_CODES)

      neighbor, neighbor_io = memory_socket
      registry.admit_connection(neighbor, "2001:db8:5:7::1")
      registry.handle(Envelope.new("join", "CCCC", "next-door"), neighbor, now)
      sent_envelopes(neighbor_io).first.kind.should eq("no_room")
    end
  end

  describe "#admit_connection" do
    it "refuses a network past its connection share" do
      registry = spec_registry(GameLimits.new(max_connections_per_network: 1))
      registry.admit_connection(memory_socket[0], "198.51.100.1").should be_true
      registry.admit_connection(memory_socket[0], "198.51.100.1").should be_false
    end
  end

  describe "rooms per network" do
    it "turns away a network that opened its share of rooms this hour" do
      registry = spec_registry(GameLimits.new(max_new_rooms_per_network_per_hour: 1))
      now = Time.instant
      first, _first_io = memory_socket
      registry.admit_connection(first, "198.51.100.1")
      registry.handle(Envelope.new("open", player_id: "a", world_identifier: "w1"), first, now)
      second, second_io = memory_socket
      registry.admit_connection(second, "198.51.100.1")
      registry.handle(Envelope.new("open", player_id: "b", world_identifier: "w2"), second, now)
      sent_envelopes(second_io).first.body.should eq(Registry::TOO_MANY_ROOMS_FROM_HERE)
    end
  end
end

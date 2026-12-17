require "./spec_helper"

private def tls_listener_capped_at(max_open_connections : Int32) : AmberGameKit::Relay::TlsListenerSettings
  AmberGameKit::Relay::TlsListenerSettings.new(max_open_connections: max_open_connections)
end

describe AmberGameKit::Relay::TlsListenerSettings do
  describe "#check_plain_listener_keeps_a_slot!" do
    # Under a shared cap of 2,000, 1,998 leaves one slot for the TLS
    # listener's own wait and one for the plain listener.
    it "accepts the largest cap that leaves the plain listener a slot, server.max_connections - 2" do
      tls_listener_capped_at(1_998).check_plain_listener_keeps_a_slot!(2_000)
    end

    it "refuses one above it, server.max_connections - 1, which lets a full TLS crowd take every slot" do
      error = expect_raises(AmberGameKit::Relay::SettingsRefused) do
        tls_listener_capped_at(1_999).check_plain_listener_keeps_a_slot!(2_000)
      end
      error.message.should eq("tls_listener.max_open_connections is 1999, above 1998: it must leave 2 of " \
                              "server.max_connections (2000) to the TLS listener's own wait and the plain listener, " \
                              "so the plain listener still answers when the TLS listener is full")
    end

    it "refuses a cap equal to server.max_connections, the sample game's 0.1.4 pair" do
      expect_raises(AmberGameKit::Relay::SettingsRefused, /tls_listener.max_open_connections is 2000, above 1998/) do
        tls_listener_capped_at(2_000).check_plain_listener_keeps_a_slot!(2_000)
      end
    end

    it "accepts the smallest shared cap with room for both listeners and one TLS connection, 3 over 1" do
      tls_listener_capped_at(1).check_plain_listener_keeps_a_slot!(3)
    end

    it "refuses 1 under a shared cap of 2, which holds only the two listeners' waits" do
      expect_raises(AmberGameKit::Relay::SettingsRefused, "tls_listener.max_open_connections is 1, above 0: it must leave 2 of " \
                                                          "server.max_connections (2) to the TLS listener's own wait and the plain listener, " \
                                                          "so the plain listener still answers when the TLS listener is full") do
        tls_listener_capped_at(1).check_plain_listener_keeps_a_slot!(2)
      end
    end

    it "accepts the smallest cap, 1" do
      tls_listener_capped_at(1).check_plain_listener_keeps_a_slot!(2_000)
    end

    it "refuses 0, one below it, which would turn every TLS connection away" do
      expect_raises(AmberGameKit::Relay::SettingsRefused, "tls_listener.max_open_connections must be at least 1, got 0") do
        tls_listener_capped_at(0).check_plain_listener_keeps_a_slot!(2_000)
      end
    end

    it "refuses 0 without a shared cap too" do
      expect_raises(AmberGameKit::Relay::SettingsRefused, "tls_listener.max_open_connections must be at least 1, got 0") do
        tls_listener_capped_at(0).check_plain_listener_keeps_a_slot!(0)
      end
    end

    it "accepts any cap when server.max_connections is 0, no shared cap" do
      tls_listener_capped_at(Int32::MAX).check_plain_listener_keeps_a_slot!(0)
    end

    it "leaves a shared cap of 1 to Amber, which refuses it when the listeners bind" do
      tls_listener_capped_at(320).check_plain_listener_keeps_a_slot!(1)
    end

    it "uses the default cap, 320, when the section leaves it out, and accepts it under 322" do
      settings = AmberGameKit::Relay::TlsListenerSettings.from_yaml("port: 2053\n")
      settings.max_open_connections.should eq(320)
      settings.check_plain_listener_keeps_a_slot!(322)
      expect_raises(AmberGameKit::Relay::SettingsRefused, /is 320, above 319/) do
        settings.check_plain_listener_keeps_a_slot!(321)
      end
    end
  end
end

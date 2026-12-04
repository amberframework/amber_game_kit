# Builders for the relay link specs (design section 2).

def page_route : AmberGameKit::Mac::RelayRoute
  AmberGameKit::Mac::RelayRoute.new("page", "wss://agentc.consulting/rally/ws")
end

def tls_route : AmberGameKit::Mac::RelayRoute
  AmberGameKit::Mac::RelayRoute.new("tls", "wss://agentc.consulting:8443/rally/ws")
end

def rally_relay_settings(tls_port : Int32? = nil) : AmberGameKit::Mac::RelaySettings
  AmberGameKit::Mac::RelaySettings.from_public_url(public_url: "https://agentc.consulting/rally/", tls_port: tls_port,
    game_identifier: "pocket_rally", max_message_bytes: 61_440)
end

def rally_relay_timing : AmberGameKit::Mac::RelayTiming
  AmberGameKit::Mac::RelayTiming.new(snapshot_every_ms: 66, drive_every_ms: 100, drive_keep_alive_ms: 1000,
    wait_for_host_ms: 60_000, party_copy_every_ms: 30_000)
end

def relay_link_with(opener : AmberGameKit::Mac::FakeRelaySocketOpener,
                    list_of_routes : Array(AmberGameKit::Mac::RelayRoute) = [page_route],
                    max_message_bytes : Int32 = 61_440) : AmberGameKit::Mac::RelayLink
  AmberGameKit::Mac::RelayLink.new(relay_socket_opener: opener, list_of_routes: list_of_routes,
    max_message_bytes: max_message_bytes, wait_for_host_ms: 60_000)
end

def relay_text(kind : String, **fields) : String
  AmberGameKit::Relay::Envelope.new(kind, **fields).to_json
end

# A link connected at *now_ms* whose socket opened on the next frame.
def open_relay_link(opener : AmberGameKit::Mac::FakeRelaySocketOpener, now_ms : Float64 = 0.0) : AmberGameKit::Mac::RelayLink
  link = relay_link_with(opener)
  link.connect(now_ms)
  opener.latest_socket.open_now
  link.advance(now_ms)
  link
end

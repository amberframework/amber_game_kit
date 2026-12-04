require "../spec_helper"

private alias Mac = AmberGameKit::Mac

describe Mac::RelayLink do
  describe "#connect" do
    it "opens the page route and owes the hello once the socket opens" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener)
      link.connect(0.0)
      opener.list_of_opened_urls.should eq ["wss://agentc.consulting/rally/ws"]
      link.state.connecting?.should be_true
      link.hello_owed?.should be_false
      opener.latest_socket.open_now
      link.advance(16.0)
      link.open?.should be_true
      link.state.online?.should be_true
      link.hello_owed?.should be_true
      link.list_of_route_attempts.should eq [Mac::RouteAttempt.new("page", "open")]
    end

    it "tries the TLS route first and falls back after TLS_ROUTE_CONNECT_TIMEOUT_MS" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, [tls_route, page_route])
      link.connect(0.0)
      tls_socket = opener.latest_socket
      tls_socket.url.should eq tls_route.url
      link.advance(2_999.0)
      opener.list_of_sockets.size.should eq 1
      link.advance(3_000.0)
      tls_socket.list_of_close_codes.should eq [4903]
      opener.latest_socket.url.should eq page_route.url
      link.list_of_route_attempts.should eq [Mac::RouteAttempt.new("tls", "timeout")]
      opener.latest_socket.open_now
      link.advance(3_016.0)
      link.remembered_route_name.should eq "page"
    end

    it "falls back at once when the TLS route fails to open" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, [tls_route, page_route])
      link.connect(0.0)
      opener.latest_socket.close_from_relay(1006)
      link.advance(100.0)
      opener.latest_socket.url.should eq page_route.url
      link.list_of_route_attempts.should eq [Mac::RouteAttempt.new("tls", "failed")]
    end

    it "ignores a late open of the socket it fell back from" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, [tls_route, page_route])
      link.connect(0.0)
      tls_socket = opener.latest_socket
      link.advance(3_000.0)
      tls_socket.open_now
      tls_socket.receive(relay_text("welcome", role: "host"))
      link.advance(3_016.0).should be_empty
      link.open?.should be_false
    end
  end

  describe "backoff" do
    it "waits 500 ms doubling to 4000 ms between failed opens" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener)
      link.connect(0.0)
      now_ms = 0.0
      list_of_waits = [] of Float64
      6.times do
        opener.latest_socket.close_from_relay(1006)
        link.advance(now_ms)
        failed_at_ms = now_ms
        count_before = opener.list_of_sockets.size
        until opener.list_of_sockets.size > count_before
          now_ms += 50.0
          link.advance(now_ms)
        end
        list_of_waits << now_ms - failed_at_ms
      end
      list_of_waits.should eq [500.0, 1_000.0, 2_000.0, 4_000.0, 4_000.0, 4_000.0]
      link.state.connecting?.should be_true
    end

    it "treats a nil open as a failed open: counted as no_free_slot, then backed off" do
      opener = Mac::FakeRelaySocketOpener.new
      opener.refuse_next_opens(2)
      link = relay_link_with(opener)
      link.connect(0.0)
      link.counters.no_free_slot.should eq 1
      link.state.offline?.should be_true
      link.list_of_route_attempts.should eq [Mac::RouteAttempt.new("page", "no_free_slot")]
      link.advance(499.0)
      opener.list_of_opened_urls.size.should eq 1
      link.advance(500.0)
      opener.list_of_opened_urls.size.should eq 2
      link.counters.no_free_slot.should eq 2
      link.advance(1_499.0)
      opener.list_of_sockets.size.should eq 0
      link.advance(1_500.0)
      opener.list_of_sockets.size.should eq 1
      opener.latest_socket.open_now
      link.advance(1_516.0)
      link.open?.should be_true
    end

    it "resets the backoff after a socket that lived SHORT_LIVED_OPEN_MS" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      opener.latest_socket.close_from_relay(1006)
      link.advance(10_000.0)
      link.advance(10_499.0)
      opener.list_of_sockets.size.should eq 1
      link.advance(10_500.0)
      opener.list_of_sockets.size.should eq 2
    end
  end

  describe "demotion" do
    it "demotes the TLS route after two short-lived opens and tries it again after RETRY_TLS_ROUTE_AFTER_MS" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, [tls_route, page_route])
      link.connect(0.0)
      now_ms = 0.0
      2.times do
        opener.latest_socket.url.should eq tls_route.url
        opener.latest_socket.open_now
        link.advance(now_ms)
        now_ms += 2_000.0
        opener.latest_socket.close_from_relay(1006)
        link.advance(now_ms)
        now_ms += 4_000.0
        link.advance(now_ms)
      end
      link.list_of_route_attempts.map(&.outcome).should eq ["open", "short_lived", "open", "short_lived", "demoted"]
      link.remembered_route_name.should eq "page"
      opener.latest_socket.url.should eq page_route.url
      opener.latest_socket.open_now
      link.advance(now_ms)
      page_opened_at_ms = now_ms
      opener.latest_socket.close_from_relay(1006)
      link.advance(page_opened_at_ms + 599_000.0)
      link.advance(page_opened_at_ms + 599_500.0)
      opener.latest_socket.url.should eq page_route.url
      opener.latest_socket.close_from_relay(1006)
      link.advance(page_opened_at_ms + 599_500.0)
      link.advance(page_opened_at_ms + 610_000.0)
      opener.latest_socket.url.should eq tls_route.url
    end

    it "judges a socket that opened and closed between two frames as a short-lived open, not a failed one" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, [tls_route, page_route])
      link.connect(0.0)
      now_ms = 0.0
      2.times do
        opener.latest_socket.url.should eq tls_route.url
        opener.latest_socket.open_now
        opener.latest_socket.close_from_relay(1006)
        now_ms += 16.0
        link.advance(now_ms)
        opener.latest_socket.list_of_sent_texts.should be_empty
        now_ms += 4_000.0
        link.advance(now_ms)
      end
      link.list_of_route_attempts.map(&.outcome).should eq ["open", "short_lived", "open", "short_lived", "demoted"]
      link.hello_owed?.should be_false
      opener.latest_socket.url.should eq page_route.url
    end
  end

  describe "#advance" do
    it "counts the relay's text ping, drops other text, and counts what it cannot read" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive("ping")
      socket.receive("hello")
      socket.receive("{not json")
      socket.receive(%({"code":"BCDF"}))
      socket.receive(relay_text("full"))
      link.advance(16.0).map(&.kind).should eq ["full"]
      link.counters.server_pings_received.should eq 1
      link.counters.texts_dropped.should eq 1
      link.counters.texts_unreadable.should eq 2
      link.counters.received_count_by_kind.should eq({"full" => 1})
      link.open?.should be_true
    end

    it "drops and counts a text larger than max_message_bytes" do
      opener = Mac::FakeRelaySocketOpener.new
      link = relay_link_with(opener, max_message_bytes: 1_000)
      link.connect(0.0)
      opener.latest_socket.open_now
      link.advance(0.0)
      opener.latest_socket.receive(relay_text("snapshot", body: "x" * 2_000))
      opener.latest_socket.receive(relay_text("snapshot", body: "{}"))
      link.advance(16.0).map(&.body).should eq ["{}"]
      link.counters.texts_oversized.should eq 1
    end

    it "stops for good on a seat_moved from the current socket" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive(relay_text("seat_moved", code: "BCDF"))
      socket.receive(relay_text("snapshot", body: "{}"))
      link.advance(16.0).map(&.kind).should eq ["seat_moved"]
      link.seat_moved?.should be_true
      link.state.seat_moved?.should be_true
      socket.list_of_close_codes.should eq [1000]
      link.connect(20.0)
      link.advance(60_000.0)
      opener.list_of_sockets.size.should eq 1
    end

    it "reads a seat_moved the relay sent just before closing, and stays stopped" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive(relay_text("seat_moved", code: "BCDF"))
      socket.close_from_relay(Mac::SEAT_MOVED_CLOSE_CODE)
      link.advance(16.0).map(&.kind).should eq ["seat_moved"]
      link.seat_moved?.should be_true
      link.state.seat_moved?.should be_true
      (32..60_032).step(100) { |now_ms| link.advance(now_ms.to_f) }
      opener.list_of_sockets.size.should eq 1
    end

    it "takes a close with SEAT_MOVED_CLOSE_CODE as seat_moved when the text never came" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      opener.latest_socket.close_from_relay(Mac::SEAT_MOVED_CLOSE_CODE)
      link.advance(16.0).map(&.kind).should eq ["seat_moved"]
      link.seat_moved?.should be_true
      (32..60_032).step(100) { |now_ms| link.advance(now_ms.to_f) }
      opener.list_of_sockets.size.should eq 1
    end

    it "answers what a closing or closed socket received before it reconnects" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive(relay_text("snapshot", body: "{}"))
      socket.close_from_relay(1006)
      link.advance(16.0).map(&.kind).should eq ["snapshot"]
      link.seat_moved?.should be_false
      link.state.offline?.should be_true
      link.advance(516.0)
      opener.list_of_sockets.size.should eq 2
    end

    it "reads a closing socket's texts and answers the close only once it is closed" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive(relay_text("snapshot", body: "{}"))
      socket.start_closing_from_relay(1001)
      link.advance(16.0).map(&.kind).should eq ["snapshot"]
      link.state.online?.should be_true
      socket.close_from_relay(1001)
      link.advance(32.0).should be_empty
      link.state.offline?.should be_true
    end

    it "stops on seat_moved while the relay is still closing the socket" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      opener.latest_socket.start_closing_from_relay(Mac::SEAT_MOVED_CLOSE_CODE)
      link.advance(16.0).map(&.kind).should eq ["seat_moved"]
      link.seat_moved?.should be_true
    end

    it "never reads a seat_moved sent to a socket it abandoned" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      old_socket = opener.latest_socket
      link.advance(45_000.0)
      old_socket.ping_count.should eq 1
      link.advance(50_000.0).should be_empty
      old_socket.list_of_close_codes.should eq [4901]
      opener.list_of_sockets.size.should eq 2
      old_socket.receive(relay_text("seat_moved", code: "BCDF"))
      opener.latest_socket.open_now
      link.advance(50_016.0).should be_empty
      link.seat_moved?.should be_false
      link.open?.should be_true
    end
  end

  describe "liveness" do
    it "pings after 45 s of silence and keeps the socket when the pong comes" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      link.advance(44_999.0)
      socket.ping_count.should eq 0
      link.advance(45_000.0)
      socket.ping_count.should eq 1
      socket.answer_pong
      link.advance(45_100.0)
      link.counters.pongs_received.should eq 1
      link.advance(60_000.0)
      socket.list_of_close_codes.should be_empty
      link.open?.should be_true
      opener.list_of_sockets.size.should eq 1
    end

    it "counts any text as heard, so a relay that pings every 30 s is never pinged" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.receive("ping")
      link.advance(30_000.0)
      link.advance(74_999.0)
      socket.ping_count.should eq 0
    end

    it "pings after a wake and replaces the socket with 4902 when no pong comes" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      opener.wake
      link.advance(1_000.0)
      socket.ping_count.should eq 1
      link.counters.wakes_seen.should eq 1
      link.advance(5_999.0)
      socket.list_of_close_codes.should be_empty
      link.advance(6_000.0)
      socket.list_of_close_codes.should eq [4902]
      link.counters.pong_timeouts.should eq 1
      opener.list_of_sockets.size.should eq 2
    end

    it "keeps the socket after a wake when the pong comes back" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      opener.wake
      link.advance(1_000.0)
      socket.answer_pong
      link.advance(1_200.0)
      link.advance(7_000.0)
      socket.list_of_close_codes.should be_empty
      opener.list_of_sockets.size.should eq 1
    end
  end

  describe "pong counting" do
    it "takes only a pong counted after the ping, never an older one" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      socket = opener.latest_socket
      socket.answer_pong
      opener.wake
      link.advance(1_000.0)
      socket.ping_count.should eq 1
      link.advance(6_000.0)
      socket.list_of_close_codes.should eq [4902]

      socket = opener.latest_socket
      socket.open_now
      link.advance(6_016.0)
      opener.wake
      link.advance(6_032.0)
      socket.answer_pong
      link.advance(6_100.0)
      link.counters.pongs_received.should eq 1
      link.advance(10_000.0)
      socket.list_of_close_codes.should be_empty
    end
  end

  describe "waiting for the host" do
    it "holds back no_room for a seated guest and asks for the hello again on a backoff" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      link.note_hello_sent
      link.seated_in_room_before = true
      socket = opener.latest_socket
      socket.receive(relay_text("no_room", code: "BCDF"))
      link.advance(100.0).should be_empty
      link.state.waiting_for_host?.should be_true
      link.advance(599.0)
      link.hello_owed?.should be_false
      link.advance(600.0)
      link.hello_owed?.should be_true
      link.note_hello_sent
      socket.receive(relay_text("no_room", code: "BCDF"))
      link.advance(700.0).should be_empty
      link.advance(1_699.0)
      link.hello_owed?.should be_false
      link.advance(1_700.0)
      link.hello_owed?.should be_true
      socket.receive(relay_text("welcome", code: "BCDF", role: "guest"))
      link.advance(1_800.0).map(&.kind).should eq ["welcome"]
      link.state.online?.should be_true
    end

    it "passes no_room on once wait_for_host_ms has gone by" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      link.seated_in_room_before = true
      socket = opener.latest_socket
      socket.receive(relay_text("no_room", code: "BCDF"))
      link.advance(0.0).should be_empty
      socket.receive(relay_text("no_room", code: "BCDF"))
      link.advance(60_000.0).map(&.kind).should eq ["no_room"]
    end

    it "passes no_room on at once for a screen that was never seated" do
      opener = Mac::FakeRelaySocketOpener.new
      link = open_relay_link(opener)
      opener.latest_socket.receive(relay_text("no_room", code: "BCDF"))
      link.advance(16.0).map(&.kind).should eq ["no_room"]
    end
  end
end

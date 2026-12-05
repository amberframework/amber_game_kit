require "./spec_helper"

# Small loads against a real kit Registry in this process: the generator
# must speak the kit relay's protocol, or every game is refused.
describe RelayLoad::RampGamesUntilTheRelayStrains do
  describe "#perform against the kit relay" do
    it "has every game accepted, with worlds and positions delivered" do
      relay = KitRelayForSpec.new
      report_path = File.tempname("relay_load_kit", ".jsonl")
      begin
        RelayLoad::RampGamesUntilTheRelayStrains.new(relay.run_settings([2, 3], report_path)).perform
        list_of_lines = KitRelayForSpec.list_of_step_lines(report_path)
        list_of_lines.map(&.games).should eq([2, 3])
        list_of_lines.each do |line|
          line.games_refused.should eq(0)
          line.games_running.should eq(line.games)
          line.world_samples.should be > 0
          line.position_samples.should be > 0
          line.screens.should eq(line.games * RelayLoad::GUEST_COUNT)
        end
        relay.registry.active_game_count.should eq(3)
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "reports no lost messages, a p99 delivery and the measured stretch when the relay passes everything on" do
      relay = KitRelayForSpec.new
      report_path = File.tempname("relay_load_kit_loss", ".jsonl")
      begin
        settings = relay.run_settings([2], report_path, step_seconds: 2)
        settings.position_form = "compact"
        settings.positions_per_second = 6.0
        settings.delivery_p99_limit_ms = 10_000.0
        settings.strains_on_message_loss = true
        RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
        line = KitRelayForSpec.list_of_step_lines(report_path).first
        line.messages_lost.should eq(0)
        line.games_with_lost_messages.should eq(0)
        line.messages_undelivered.should eq(0)
        line.phones_gone.should eq(0)
        line.generator_errors.should eq(0)
        line.delivery_samples.should be > 0
        line.delivery_p99_ms.should be >= 0.0
        (line.measured_to_unix_s - line.measured_from_unix_s).should be_close(2.0, 0.5)
        File.read(report_path).should_not contain(%("verdict"))
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "counts positions the relay dropped as lost, and stops the ramp there" do
      relay = KitRelayForSpec.new(drops_every_nth_position: 5)
      report_path = File.tempname("relay_load_kit_dropped", ".jsonl")
      begin
        settings = relay.run_settings([1, 2], report_path, step_seconds: 2)
        settings.strains_on_message_loss = true
        RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
        list_of_lines = KitRelayForSpec.list_of_step_lines(report_path)
        list_of_lines.size.should eq(1)
        list_of_lines.first.messages_lost.should be > 0
        list_of_lines.first.games_with_lost_messages.should eq(1)
        File.read(report_path).should contain(%("reason":"message_loss"))
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "counts compact positions the relay dropped as lost" do
      relay = KitRelayForSpec.new(drops_every_nth_position: 5)
      report_path = File.tempname("relay_load_kit_dropped_compact", ".jsonl")
      begin
        settings = relay.run_settings([1], report_path, step_seconds: 2)
        settings.position_form = "compact"
        settings.strains_on_message_loss = true
        RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
        KitRelayForSpec.list_of_step_lines(report_path).first.messages_lost.should be > 0
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "counts deliveries a relay never made as undelivered, though no later message shows a gap" do
      relay = KitRelayForSpec.new(swallows_positions: true)
      report_path = File.tempname("relay_load_kit_undelivered", ".jsonl")
      begin
        settings = relay.run_settings([1], report_path, step_seconds: 2)
        settings.position_form = "compact"
        settings.positions_per_second = 6.0
        settings.strains_on_message_loss = true
        RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
        line = KitRelayForSpec.list_of_step_lines(report_path).first
        line.messages_lost.should eq(0)
        line.messages_undelivered.should be > 0
        File.read(report_path).should contain(%("reason":"message_undelivered"))
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "opens every guest's direct link through direct_link_signal and rtc_status" do
      relay = KitRelayForSpec.new
      report_path = File.tempname("relay_load_kit_p2p", ".jsonl")
      begin
        settings = relay.run_settings([2], report_path, step_seconds: 3)
        settings.p2p_mode = RelayLoad::P2pMode::Direct
        RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
        line = KitRelayForSpec.list_of_step_lines(report_path).first
        line.games_refused.should eq(0)
        line.games_running.should eq(2)
        line.screens_on_channel.should eq(line.screens)
        line.signal_samples.should be > 0
        line.handshake_samples.should be > 0
        # Every snapshot goes to the relay, which feeds no guest on a channel.
        relay.registry.relay_only_screen_share.should eq(0.0)
      ensure
        relay.close
        File.delete?(report_path)
      end
    end
  end
end

describe RelayLoad::SimulatedScreen do
  describe "a phone whose socket closes" do
    it "rejoins as a guest with its seat token" do
      relay = KitRelayForSpec.new
      traffic_log = RelayLoad::TrafficLog.new
      begin
        game = RelayLoad::SimulateOneGame.new(relay.run_settings([1], ""), traffic_log, 0)
        game.perform
        game.is_running?.should be_true
        guest = game.list_of_phones[1]
        guest.seat_token.should_not be_empty
        guest.drop_connection
        KitRelayForSpec.wait_until { traffic_log.take_counts.rejoins_welcomed > 0 }
        counts = traffic_log.take_counts
        counts.rejoins_welcomed.should eq(1)
        counts.rejoins_seat_proven.should eq(1)
        counts.rejoins_turned_away.should eq(0)
        guest.code.should eq(game.list_of_phones[0].code)
        game.list_of_phones.each(&.stop)
      ensure
        relay.close
      end
    end

    it "reopens its code as the host with its reopen token, seated as a guest once the role moved on" do
      relay = KitRelayForSpec.new(AmberGameKit::Relay::GameLimits.new(host_handoff_grace_seconds: 0))
      traffic_log = RelayLoad::TrafficLog.new
      begin
        game = RelayLoad::SimulateOneGame.new(relay.run_settings([1], ""), traffic_log, 0)
        game.perform
        host = game.list_of_phones[0]
        code = host.code
        host.reopen_token.should_not be_empty
        host.drop_connection
        # The relay hands the host role to the first guest, which takes up
        # the host's sending.
        KitRelayForSpec.wait_until { game.list_of_phones[1].hosting? }
        game.list_of_phones[1].hosting?.should be_true
        KitRelayForSpec.wait_until(5.seconds) { host.rejoin_count == 1 && !host.hosting? }
        KitRelayForSpec.wait_until { traffic_log.take_counts.rejoins_welcomed == 1 }
        # Back in the same room: an `open` without a valid reopen token
        # would have opened a fresh code.
        host.code.should eq(code)
        host.hosting?.should be_false
        relay.registry.room_count.should eq(1)
        game.list_of_phones.each(&.stop)
      ensure
        relay.close
      end
    end
  end
end

# `--transport`: each phone's socket as an HTTP/1.1 Upgrade (AC5's default)
# or as an RFC 8441 stream of an HTTP/2 connection, against a relay on TLS 1.3.
describe "RelayLoad --transport" do
  it "reports transport h1 by default, with every socket an HTTP/1.1 Upgrade" do
    relay = KitRelayForSpec.new(serves_tls: true)
    report_path = File.tempname("relay_load_kit_h1", ".jsonl")
    begin
      RelayLoad::RampGamesUntilTheRelayStrains.new(relay.run_settings([2], report_path)).perform
      line = KitRelayForSpec.list_of_step_lines(report_path).first
      line.transport.should eq("h1")
      line.sockets_over_h1.should eq(8)
      line.sockets_over_h2.should eq(0)
      line.games_running.should eq(2)
      File.read_lines(report_path).first.should contain(%("requested_transport":"h1"))
    ensure
      relay.close
      File.delete?(report_path)
    end
  end

  it "runs every phone over its own HTTP/2 connection with --transport h2, delivering with nothing lost" do
    relay = KitRelayForSpec.new(serves_tls: true)
    report_path = File.tempname("relay_load_kit_h2", ".jsonl")
    begin
      settings = relay.run_settings([2], report_path)
      settings.transport = RelayLoad::Transport::Http2
      settings.position_form = "compact"
      settings.positions_per_second = 6.0
      settings.strains_on_message_loss = true
      settings.delivery_p99_limit_ms = 10_000.0
      ramp = RelayLoad::RampGamesUntilTheRelayStrains.new(settings)
      ramp.perform
      line = KitRelayForSpec.list_of_step_lines(report_path).first
      line.transport.should eq("h2")
      line.sockets_over_h2.should eq(8)
      line.sockets_over_h1.should eq(0)
      line.games_running.should eq(2)
      line.position_samples.should be > 0
      line.world_samples.should be > 0
      line.messages_lost.should eq(0)
      line.messages_undelivered.should eq(0)
      File.read(report_path).should_not contain(%("verdict"))
      ramp.list_of_games.each { |game| game.list_of_phones.each(&.stop) }
    ensure
      relay.close
      File.delete?(report_path)
    end
  end

  it "shares one HTTP/2 connection among --phones-per-connection phones" do
    relay = KitRelayForSpec.new(serves_tls: true)
    settings = relay.run_settings([1], "")
    settings.transport = RelayLoad::Transport::Http2
    settings.phones_per_connection = 4
    pool = RelayLoad::Http2ConnectionPool.new(settings)
    begin
      pool.owns_whole_connection?.should be_false
      (0..3).map { |phone_number| pool.client_for(phone_number) }.uniq.size.should eq(1)
      pool.client_for(4).should_not be(pool.client_for(3))
      traffic_log = RelayLoad::TrafficLog.new
      game = RelayLoad::SimulateOneGame.new(settings, traffic_log, 0, pool)
      game.perform
      game.is_running?.should be_true
      pool.client_for(0).protocol.should eq(Amber::HTTP2::Client::Protocol::HTTP2)
      traffic_log.take_counts.socket_count_by_transport[RelayLoad::Transport::Http2].should eq(4)
      game.list_of_phones.each(&.stop)
    ensure
      relay.close
    end
  end

  it "falls back to HTTP/1.1 and reports transport h1 when the relay offers no extended CONNECT" do
    relay = KitRelayForSpec.new(serves_tls: true, allows_extended_connect: false)
    report_path = File.tempname("relay_load_kit_h2_fallback", ".jsonl")
    begin
      settings = relay.run_settings([1], report_path)
      settings.transport = RelayLoad::Transport::Http2
      RelayLoad::RampGamesUntilTheRelayStrains.new(settings).perform
      line = KitRelayForSpec.list_of_step_lines(report_path).first
      line.transport.should eq("h1")
      line.sockets_over_h1.should eq(4)
      line.sockets_over_h2.should eq(0)
      line.games_running.should eq(1)
      File.read_lines(report_path).first.should contain(%("requested_transport":"h2"))
    ensure
      relay.close
      File.delete?(report_path)
    end
  end
end

# A phone whose HTTP/2 WebSocket fails in a way Amber's client reports as its
# own error is lost (counted in `phones_gone`), never rejoined, and its
# generator keeps running.
describe "RelayLoad --transport h2 lost phones" do
  it "loses the phone on a WebSocketProtocolError, and on no other IO::Error" do
    RelayLoad.loses_the_phone?(Amber::HTTP2::Client::WebSocketProtocolError.new("1009")).should be_true
    # The client released the stream itself: the phone rejoins, as over HTTP/1.1.
    RelayLoad.loses_the_phone?(Amber::HTTP2::Client::StreamClosedError.new("released")).should be_false
    RelayLoad.loses_the_phone?(Amber::HTTP2::Client::ConnectionLostError.new("gone")).should be_false
    RelayLoad.loses_the_phone?(IO::Error.new("closed")).should be_false
  end

  it "counts every phone gone, with no rejoin, when the relay sends each one a message over its limit" do
    relay = KitRelayForSpec.new(serves_tls: true, answers_a_position_with_bytes: 16_384)
    settings = relay.run_settings([1], "")
    settings.transport = RelayLoad::Transport::Http2
    settings.max_relay_message_bytesize = 8_192_i64
    pool = RelayLoad::Http2ConnectionPool.new(settings)
    begin
      game = RelayLoad::SimulateOneGame.new(settings, RelayLoad::TrafficLog.new, 0, pool)
      game.perform
      game.is_running?.should be_true
      KitRelayForSpec.wait_until { game.count_phones_gone == RelayLoad::GUEST_COUNT + 1 }
      game.count_phones_gone.should eq(RelayLoad::GUEST_COUNT + 1)
      game.list_of_phones.sum(&.rejoin_count).should eq(0)
      # The generator still serves new phones after losing these.
      second_game = RelayLoad::SimulateOneGame.new(settings, RelayLoad::TrafficLog.new, 1, pool)
      second_game.perform
      second_game.is_running?.should be_true
      second_game.list_of_phones.each(&.stop)
    ensure
      relay.close
    end
  end
end

# Phones that share one HTTP/2 connection (`--phones-per-connection`): ending
# one phone ends its stream only, never the connection under the others.
describe "RelayLoad --phones-per-connection sibling phones" do
  it "keeps the other phones on a shared HTTP/2 connection sending and receiving when one phone stops" do
    relay = KitRelayForSpec.new(serves_tls: true)
    settings = relay.run_settings([1], "")
    settings.transport = RelayLoad::Transport::Http2
    settings.phones_per_connection = 4
    pool = RelayLoad::Http2ConnectionPool.new(settings)
    begin
      game = RelayLoad::SimulateOneGame.new(settings, RelayLoad::TrafficLog.new, 0, pool)
      game.perform
      game.is_running?.should be_true
      stopped_guest = game.list_of_phones[3]
      list_of_siblings = game.list_of_phones[0, 3]
      stopped_guest.stop
      # Past REJOIN_DELAY: a sibling whose stream ended with the stopped
      # phone's would have rejoined by now.
      sleep 1.5.seconds
      list_of_positions_sent_before = list_of_siblings.map(&.positions_sent)
      list_of_heard_before = list_of_siblings.map do |phone|
        list_of_siblings.reject(phone).map { |other| phone.last_heard(RelayLoad::POSITION_STREAM_KIND, other.player_id) || 0_i64 }
      end
      sleep 1.second
      list_of_siblings.each_with_index do |phone, index|
        phone.stopped?.should be_false
        phone.rejoin_count.should eq(0)
        phone.positions_sent.should be > list_of_positions_sent_before[index]
        list_of_heard_now = list_of_siblings.reject(phone).map { |other| phone.last_heard(RelayLoad::POSITION_STREAM_KIND, other.player_id) || 0_i64 }
        list_of_heard_now.zip(list_of_heard_before[index]).each { |(heard_now, heard_before)| heard_now.should be > heard_before }
      end
      stopped_guest.rejoin_count.should eq(0)
      game.list_of_phones.each(&.stop)
    ensure
      relay.close
    end
  end
end

# An exception from the generator's own code in a phone's read loop is a bug
# in this tool, not a relay drop: the phone stops, the step counts it, and
# no rejoin is blamed on the relay.
describe "RelayLoad generator errors" do
  it "stops the phone and counts a generator error, with no rejoin, when the phone's own message handling raises" do
    relay = KitRelayForSpec.new
    settings = relay.run_settings([1], "")
    traffic_log = RelayLoad::TrafficLog.new
    pool = RelayLoad::Http2ConnectionPool.new(settings)
    world_identifier = RelayLoad::RunSettings.world_identifier_for(0)
    opening_world_body = -> { %({"t":0,"n":0}) }
    host = RelayLoad::SimulatedScreen.new(settings, traffic_log, RelayLoad::RunSettings.player_id_for(0, 0), world_identifier,
      RelayLoad::GameShape::Off, true, opening_world_body, 0, pool, 0)
    host.on_relay_event { |envelope, _received_at| raise KeyError.new("no seat for #{envelope.kind}") }
    host.listen
    guest = nil
    begin
      host.say_hello
      code = host.wait_for_welcome
      code.should_not be_empty
      # The host hears peer_joined, and its handler raises.
      joining_guest = RelayLoad::SimulatedScreen.new(settings, traffic_log, RelayLoad::RunSettings.player_id_for(0, 1),
        world_identifier, RelayLoad::GameShape::Off, false, opening_world_body, 0, pool, 1)
      guest = joining_guest
      joining_guest.listen
      joining_guest.join(code)
      KitRelayForSpec.wait_until { host.stopped? }
      # Past REJOIN_DELAY, so a rejoin would have shown.
      sleep 1.5.seconds
      host.stopped?.should be_true
      host.rejoin_count.should eq(0)
      counts = traffic_log.take_counts
      counts.generator_error_count.should eq(1)
      counts.rejoins_welcomed.should eq(0)
    ensure
      host.stop
      guest.try(&.stop)
      relay.close
    end
  end
end

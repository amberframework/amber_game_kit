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
        line.delivery_samples.should be > 0
        line.delivery_p99_ms.should be >= 0.0
        (line.measured_to_unix_s - line.measured_from_unix_s).should be_close(2.0, 0.5)
        File.read(report_path).should_not contain(%("verdict"))
      ensure
        relay.close
        File.delete?(report_path)
      end
    end

    it "counts positions the relay dropped past their allowance as lost, and stops the ramp there" do
      relay = KitRelayForSpec.new
      report_path = File.tempname("relay_load_kit_dropped", ".jsonl")
      begin
        settings = relay.run_settings([1, 2], report_path, step_seconds: 2)
        # The kit allows 20 positions a second (40 at once); 60 a second overruns it.
        settings.positions_per_second = 60.0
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

    it "counts compact positions the relay dropped past their allowance as lost" do
      relay = KitRelayForSpec.new
      report_path = File.tempname("relay_load_kit_dropped_compact", ".jsonl")
      begin
        settings = relay.run_settings([1], report_path, step_seconds: 2)
        settings.position_form = "compact"
        settings.positions_per_second = 60.0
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

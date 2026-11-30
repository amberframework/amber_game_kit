require "./spec_helper"

describe RelayLoad::CheckThatEveryGameRanOnce do
  describe "#perform" do
    it "passes a step whose games each started once" do
      RelayLoad::CheckThatEveryGameRanOnce.new(10, 10, 10).perform.should be_nil
    end

    it "fails a step that lost a game" do
      RelayLoad::CheckThatEveryGameRanOnce.new(9, 9, 10).perform
        .should eq("9 distinct games performed (9 performs) for 10 requested")
    end

    it "fails a step that started a game twice" do
      RelayLoad::CheckThatEveryGameRanOnce.new(10, 11, 10).perform
        .should eq("10 distinct games performed (11 performs) for 10 requested")
    end

    it "fails a step that started one game twice in place of another (the while-loop capture)" do
      RelayLoad::CheckThatEveryGameRanOnce.new(9, 10, 10).perform
        .should eq("9 distinct games performed (10 performs) for 10 requested")
    end
  end
end

describe RelayLoad::SimulateOneGame do
  describe "#perform" do
    it "counts a game the relay refused once, so the self-check passes it" do
      settings = RelayLoadSpec.settings_against_a_refusing_relay
      traffic_log = RelayLoad::TrafficLog.new
      game = RelayLoad::SimulateOneGame.new(settings, traffic_log, 0)
      game.perform
      game.perform_count.should eq(1)
      game.is_running?.should be_false
      traffic_log.take_counts.refused_games.should eq(1)
      RelayLoad::CheckThatEveryGameRanOnce.new(1, game.perform_count, 1).perform.should be_nil
    end
  end
end

describe RelayLoad::RampGamesUntilTheRelayStrains do
  describe "#open_games_until" do
    it "starts every game exactly once while the games' context is busy" do
      ramp = RelayLoad::RampGamesUntilTheRelayStrains.new(RelayLoadSpec.settings_against_a_refusing_relay)
      RelayLoadSpec.occupy(ramp.list_of_contexts.first, 300.milliseconds)
      ramp.open_games_until(5)
      RelayLoadSpec.wait_for_performs(ramp.list_of_games, 5)
      ramp.list_of_games.map(&.perform_count).should eq([1, 1, 1, 1, 1])
    end

    it "adds only the games past the ones already open" do
      ramp = RelayLoad::RampGamesUntilTheRelayStrains.new(RelayLoadSpec.settings_against_a_refusing_relay(worker_count: 2))
      ramp.open_games_until(3)
      ramp.open_games_until(6)
      RelayLoadSpec.wait_for_performs(ramp.list_of_games, 6)
      ramp.list_of_games.map(&.perform_count).should eq([1, 1, 1, 1, 1, 1])
    end
  end
end

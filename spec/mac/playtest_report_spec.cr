require "./spec_helper"

describe AmberGameKit::Mac::Playtest::PlaytestReport do
  it "writes and reads back as JSON with every measure the budget check reads" do
    stages = [AmberGameKit::Mac::Playtest::StageResult.new("walk", true, "walked", 1_000.0)]
    distribution = AmberGameKit::Mac::Playtest::Distribution.of([1.0, 2.0, 3.0])
    report = AmberGameKit::Mac::Playtest::PlaytestReport.new(
      game: "spec_game", list_of_stage_results: stages, expected_stage_count: 1,
      frames: AmberGameKit::Mac::Playtest::FrameCounts.new(100, 100, 0, 100, 3),
      frame_work_ms: distribution,
      frame_interval_ms: AmberGameKit::Mac::Playtest::FrameIntervals.new(16.7, 16.9, 30.0, 99, 1, "note"),
      gpu_ms: distribution,
      input_to_rendered_ms: AmberGameKit::Mac::Playtest::InputToRendered.new(17.0, 18.0, 20.0, 40, "note"),
      routes_proven: AmberGameKit::Mac::Playtest::RoutesProven.new(true, false, true, "simulated"),
      keys_posted: AmberGameKit::Mac::Playtest::KeysPosted.new(10, 0), dropped_physics_steps: 0,
      save_fingerprint: "uses=1", save_file: "/tmp/save.json", save_writes: 2,
      list_of_memory_samples: [AmberGameKit::Mac::Playtest::MemorySample.new(10_000.0, 1_000_u64, 2_000_u64, 100_000_i64)],
      memory_note: "note", elapsed_ms: 75_000.0, wall_clock_seconds: 75.2,
      session_locked: AmberGameKit::Mac::Playtest::SessionLocked.new(false, false), game_facts: {"laps" => "3"})
    report.all_stages_passed?.should be_true
    read_back = AmberGameKit::Mac::Playtest::PlaytestReport.from_json(report.to_json)
    read_back.report_format.should eq "amber_game_kit.mac_playtest/1"
    read_back.frame_work_ms.p95.should eq 3.0
    read_back.input_to_rendered_ms.max.should eq 20.0
    read_back.list_of_memory_samples.first.resident_kib.should eq 100_000
    JSON.parse(report.to_json)["list_of_stage_results"][0]["passed"].as_bool.should be_true
  end

  it "fails the stages when fewer ran than the script expects" do
    stages = [AmberGameKit::Mac::Playtest::StageResult.new("walk", true, "walked", 1_000.0)]
    report = AmberGameKit::Mac::Playtest::PlaytestReport.from_json(%({"game":"g","list_of_stage_results":[],"expected_stage_count":2,) +
                                                                   %("all_stages_passed":true,"frames":{"rendered":0,"recorded":0,"dropped_by_recorder":0,"drawables_presented":0,"stills_written":0},) +
                                                                   %("frame_work_ms":{"p50":0,"p95":0,"max":0,"count":0},"frame_interval_ms":{"p50":0,"p95":0,"max":0,"count":0,"hitches_over_25_ms":0,"note":""},) +
                                                                   %("gpu_ms":{"p50":0,"p95":0,"max":0,"count":0},"input_to_rendered_ms":{"p50":0,"p95":0,"max":0,"count":0,"note":""},) +
                                                                   %("routes_proven":{"keys_through_application":false,"keys_through_window":false,"window_presented":false,"controller":""},) +
                                                                   %("keys_posted":{"through_application":0,"through_window":0},"dropped_physics_steps":0,"save_fingerprint":"","save_file":"",) +
                                                                   %("save_writes":0,"list_of_memory_samples":[],"memory_note":"","elapsed_ms":0,"wall_clock_seconds":0,) +
                                                                   %("session_locked":{"at_start":false,"at_end":false},"game_facts":{}}))
    report.expected_stage_count.should eq 2
    AmberGameKit::Mac::Playtest::PlaytestReport.new(
      game: "g", list_of_stage_results: stages, expected_stage_count: 2, frames: report.frames,
      frame_work_ms: report.frame_work_ms, frame_interval_ms: report.frame_interval_ms, gpu_ms: report.gpu_ms,
      input_to_rendered_ms: report.input_to_rendered_ms, routes_proven: report.routes_proven, keys_posted: report.keys_posted,
      dropped_physics_steps: 0, save_fingerprint: "", save_file: "", save_writes: 0,
      list_of_memory_samples: [] of AmberGameKit::Mac::Playtest::MemorySample, memory_note: "", elapsed_ms: 0.0,
      wall_clock_seconds: 0.0, session_locked: report.session_locked, game_facts: {} of String => String).all_stages_passed?.should be_false
  end
end

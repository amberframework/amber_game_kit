require_relative "spec_helper"
require_relative "../hosted_runner_calibration"

describe "hosted_runner_calibration" do
  include ToolingSpecHelper

  def run_file(frame_work)
    {
      "runner" => "hosted", "utc" => "2026-11-30T18:00:00Z", "resume_ms" => 900.0, "transferred_bytes_before_first_playable" => 1_500_000,
      "list_of_checks" => [{ "name" => "a", "passed" => true }],
      "probe" => { "frame_work_ms" => frame_work, "list_of_response_samples" => [{ "action_kind" => "button", "response_ms" => 12.0 }] },
    }
  end

  it "summarizes a run with nearest-rank percentiles" do
    summary = AmberGameKit::Tooling::SummarizeCalibrationRun.new(run: run_file((1..100).map(&:to_f)), label: "run 1").perform.summary
    assert_equal 50.0, summary["frame_work_p50_ms"]
    assert_equal 95.0, summary["frame_work_p95_ms"]
    assert_equal 99.0, summary["frame_work_p99_ms"]
    assert_equal({ "button" => 12.0 }, summary["input_response_p95_ms_by_kind"])
    assert summary["checks_passed"]
  end

  it "refuses a run without frame-work samples" do
    assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::SummarizeCalibrationRun.new(run: run_file([]), label: "x").perform
    end
  end

  it "sets each ceiling to the largest measurement times the headroom, never below the default" do
    default_budget = { "frame_work_p95_ms" => 16.7, "frame_work_p99_ms" => 33.4 }
    list_of_runs = (1..10).map { |index| { "frame_work_p95_ms" => 10.0 + index, "frame_work_p99_ms" => 12.0 + index * 0.01 } }
    budget = AmberGameKit::Tooling::CeilingsFromCalibration.new(list_of_runs: list_of_runs, default_budget: default_budget).perform.hosted_budget
    assert_equal true, budget["calibrated"]
    assert_equal 30.0, budget["frame_work_p95_ms"]
    assert_equal 33.4, budget["frame_work_p99_ms"]
  end

  it "refuses fewer than 10 runs" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::CeilingsFromCalibration.new(list_of_runs: [{}] * 9, default_budget: {}).perform
    end
    assert_match(/needs 10 runs, got 9/, error.message)
  end
end

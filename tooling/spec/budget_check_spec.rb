require_relative "spec_helper"
require_relative "../budget_check"

describe "budget_check" do
  include ToolingSpecHelper

  def default_budget
    JSON.parse(File.read(File.join(kit_root, "tooling", "budgets", "default.json")))
  end

  # Fixed hosted ceilings, so the specs hold whatever calibration writes.
  def hosted_budget
    { "calibrated" => true, "frame_work_p95_ms" => 33.4, "frame_work_p99_ms" => 66.8, "input_response_p95_ms" => 171.5 }
  end

  def kit_hosted_budget
    JSON.parse(File.read(File.join(kit_root, "tooling", "budgets", "hosted_runner.json")))
  end

  def samples(kind, count, response_ms)
    Array.new(count) { { "action_kind" => kind, "device" => "touch", "response_ms" => response_ms } }
  end

  # A run that meets every default number.
  def passing_run
    {
      "game" => "sample_game", "kit_commit" => "abc", "runner" => "reference",
      "declared_action_kinds" => %w[axis2 button],
      "probe" => {
        "kit_probe_version" => 1,
        "frame_work_ms" => Array.new(200) { |index| 4.0 + (index % 10) },
        "frame_interval_ms" => Array.new(200) { 16.7 },
        "long_animation_frame_count" => 1, "long_animation_frame_over_budget_count" => 0,
        "list_of_response_samples" => samples("axis2", 30, 40.0) + samples("button", 31, 55.0),
        "first_playable_at_ms" => 900.0, "world_drawn_at_ms" => 900.0,
        "wasm_memory_bytes" => 20_000_000, "wasm_memory_peak_bytes" => 21_000_000,
      },
      "transferred_bytes_before_first_playable" => 1_500_000,
      "resume_ms" => 1200.0,
    }
  end

  def check(run, game_budget: nil, is_hosted: false)
    budget = AmberGameKit::Tooling::BudgetForRun.new(default_budget: default_budget, game_budget: game_budget,
                                                     hosted_budget: hosted_budget, is_hosted: is_hosted).perform
    AmberGameKit::Tooling::CheckRunAgainstBudget.new(run: run, budget: budget).perform
  end

  def missed_measures(result)
    result.list_of_missed_lines.map(&:measure)
  end

  it "passes a run inside every budget and prints the table" do
    result = check(passing_run)
    assert result.passed?, result.table
    assert_match(/\Ameasure\s+value\s+budget\s+pass/, result.table)
    assert_match(/frame_work_p95_ms\s+13.0\s+<= 16.7\s+pass/, result.table)
  end

  it "names each missed measure" do
    run = passing_run
    run["probe"]["frame_work_ms"] = Array.new(100) { 20.0 }
    run["probe"]["frame_interval_ms"] = Array.new(90) { 16.7 } + Array.new(10) { 50.0 }
    run["probe"]["list_of_response_samples"] = samples("axis2", 30, 150.0) + samples("button", 5, 20.0)
    run["probe"]["wasm_memory_peak_bytes"] = 70_000_000
    run["transferred_bytes_before_first_playable"] = 5_000_000
    run["resume_ms"] = 3500.0
    assert_equal %w[frame_work_p95_ms dropped_frames_percent input_response_p95_ms[axis2] input_response_samples[button]
                    wasm_memory_peak_bytes first_load_bytes resume_ms].sort,
                 missed_measures(check(run)).sort
    assert_includes missed_measures(check(passing_run.merge("probe" => passing_run["probe"].merge("frame_work_ms" => Array.new(100) { |index| index < 98 ? 5.0 : 40.0 })))), "frame_work_p99_ms"
  end

  it "counts a missing measure as a miss" do
    run = passing_run
    run.delete("resume_ms")
    run.delete("transferred_bytes_before_first_playable")
    assert_equal %w[first_load_bytes resume_ms], missed_measures(check(run)).sort
  end

  it "fails a declared action kind with no samples" do
    run = passing_run
    run["declared_action_kinds"] = %w[axis2 button tap_target]
    assert_equal ["input_response_p95_ms[tap_target]", "input_response_samples[tap_target]"], missed_measures(check(run)).sort
  end

  it "lets a game tighten a number" do
    result = check(passing_run, game_budget: { "frame_work_p95_ms" => 10.0, "input_response_min_samples_per_kind" => 31 })
    assert_equal ["frame_work_p95_ms", "input_response_samples[axis2]"], missed_measures(result).sort
  end

  it "refuses a game budget that loosens a number" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) { check(passing_run, game_budget: { "frame_work_p95_ms" => 20.0 }) }
    assert_match(/loosens frame_work_p95_ms/, error.message)
    error = assert_raises(AmberGameKit::Tooling::Refusal) { check(passing_run, game_budget: { "input_response_min_samples_per_kind" => 10 }) }
    assert_match(/loosens input_response_min_samples_per_kind/, error.message)
    assert_raises(AmberGameKit::Tooling::Refusal) { check(passing_run, game_budget: { "frame_rate" => 1 }) }
  end

  it "uses the hosted ceilings for frame work and skips dropped frames on hosted runners" do
    run = passing_run
    run["probe"]["frame_work_ms"] = Array.new(100) { 30.0 }
    run["probe"]["frame_interval_ms"] = Array.new(50) { 16.7 } + Array.new(50) { 60.0 }
    refute check(run).passed?
    result = check(run, is_hosted: true)
    assert result.passed?, result.table
    assert_match(/dropped_frames_percent.*skip/, result.table)
    run["probe"]["frame_work_ms"] = Array.new(100) { 40.0 }
    assert_equal ["frame_work_p95_ms"], missed_measures(check(run, is_hosted: true))
  end

  it "uses the hosted input-response ceiling on hosted runners and the strict one elsewhere" do
    run = passing_run
    run["probe"]["list_of_response_samples"] = samples("axis2", 30, 114.0) + samples("button", 31, 105.0)
    assert_equal ["input_response_p95_ms[axis2]", "input_response_p95_ms[button]"], missed_measures(check(run))
    result = check(run, is_hosted: true)
    assert result.passed?, result.table
    assert_match(/input_response_p95_ms\[axis2\]\s+114.0\s+<= 171.5\s+pass/, result.table)
    run["probe"]["list_of_response_samples"] = samples("axis2", 30, 180.0) + samples("button", 31, 105.0)
    assert_equal ["input_response_p95_ms[axis2]"], missed_measures(check(run, is_hosted: true))
  end

  it "refuses a hosted budget without a replaced ceiling" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::BudgetForRun.new(default_budget: default_budget, hosted_budget: hosted_budget.reject { |key, _| key == "input_response_p95_ms" },
                                              is_hosted: true).perform
    end
    assert_match(/hosted_runner.json has no input_response_p95_ms/, error.message)
  end

  it "ships a hosted budget with every replaced ceiling, none stricter than the reference budget" do
    AmberGameKit::Tooling::BudgetForRun::LIST_OF_HOSTED_KEYS.each do |key|
      assert kit_hosted_budget[key].is_a?(Numeric), "hosted_runner.json has no #{key}"
      assert_operator kit_hosted_budget[key], :>=, default_budget[key]
    end
  end

  it "fails an unresponsive soak minute" do
    run = passing_run
    run["soak_minutes"] = [{ "minute" => 1, "responsive" => true, "wasm_memory_bytes" => 1 },
                           { "minute" => 2, "responsive" => false, "wasm_memory_bytes" => 1 }]
    assert_equal ["soak_unresponsive_minutes"], missed_measures(check(run))
  end

  it "exits through the command with the missed lines printed" do
    Dir.mktmpdir do |dir|
      run = passing_run
      run["resume_ms"] = 9000.0
      run_path = write_json(File.join(dir, "build", "playtest", "run.json"), run)
      output = StringIO.new
      result = AmberGameKit::Tooling::BudgetCheckCommand.new([run_path], game_root: dir, output: output).perform
      refute result.passed?
      assert_match(/MISSED resume_ms: 9000.0 \(budget <= 3000.0\)/, output.string)
      write_json(File.join(dir, "config", "performance_budget.json"), "resume_max_ms" => 9500.0)
      assert_raises(AmberGameKit::Tooling::Refusal) do
        AmberGameKit::Tooling::BudgetCheckCommand.new([run_path], game_root: dir, output: StringIO.new).perform
      end
    end
  end
end

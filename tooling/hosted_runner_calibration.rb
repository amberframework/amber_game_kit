#!/usr/bin/ruby
# Calibrates the frame-work and input-response ceilings GitHub-hosted
# runners are held to
# (tooling/budgets/hosted_runner.json, design section 7).
#
#   /usr/bin/ruby tooling/hosted_runner_calibration.rb report build/playtest/<run>.json [--label NAME]
#     prints one line, CALIBRATION {...}, with the run's frame-work and response numbers
#     (the calibration workflow runs this after each of its 10 playtests);
#   /usr/bin/ruby tooling/hosted_runner_calibration.rb ceilings tooling/budgets/hosted_runner_calibration.json
#     reads the 10 measurements and prints the hosted_runner.json they give.
#
# A ceiling is the largest measured percentile across the runs (for input
# response, across every action kind of every run) times
# HEADROOM, rounded up to 0.1 ms, and never below the kit's strict default
# (the reference runner's number). Percentiles are nearest rank, as
# budget_check.rb computes them.
require_relative "kit_tooling"

module AmberGameKit
  module Tooling
    # One playtest run file reduced to the numbers calibration keeps.
    class SummarizeCalibrationRun
      attr_reader :summary

      def initialize(run:, label:)
        @run = run
        @label = label
      end

      def perform
        probe = @run["probe"].is_a?(Hash) ? @run["probe"] : {}
        frame_work = Array(probe["frame_work_ms"]).select { |value| value.is_a?(Numeric) }
        raise Refusal, "the run file has no frame_work_ms" if frame_work.empty?
        samples = Array(probe["list_of_response_samples"])
        response_p95_by_kind = samples.group_by { |sample| sample["action_kind"] }.map do |kind, list|
          [kind, Tooling.percentile(list.map { |sample| sample["response_ms"] }, 0.95)]
        end.to_h
        @summary = {
          "label" => @label, "runner" => @run["runner"], "utc" => @run["utc"], "frame_count" => frame_work.size,
          "frame_work_p50_ms" => Tooling.percentile(frame_work, 0.50), "frame_work_p95_ms" => Tooling.percentile(frame_work, 0.95),
          "frame_work_p99_ms" => Tooling.percentile(frame_work, 0.99), "frame_work_max_ms" => frame_work.max,
          "frame_interval_p50_ms" => Tooling.percentile(Array(probe["frame_interval_ms"]), 0.50),
          "frame_interval_p95_ms" => Tooling.percentile(Array(probe["frame_interval_ms"]), 0.95),
          "input_response_p95_ms_by_kind" => response_p95_by_kind,
          "resume_ms" => @run["resume_ms"], "first_load_bytes" => @run["transferred_bytes_before_first_playable"],
          "checks_passed" => Array(@run["list_of_checks"]).all? { |check| check["passed"] },
        }
        self
      end
    end

    # The hosted ceilings from a list of run summaries.
    class CeilingsFromCalibration
      HEADROOM = 1.5
      MIN_RUNS = 10

      attr_reader :hosted_budget

      def initialize(list_of_runs:, default_budget:)
        @list_of_runs = list_of_runs
        @default_budget = default_budget
      end

      def perform
        raise Refusal, "calibration needs #{MIN_RUNS} runs, got #{@list_of_runs.size}" if @list_of_runs.size < MIN_RUNS
        @hosted_budget = {
          "note" => "GitHub-hosted runner (macos-26 arm64) ceilings: the largest frame-work p95 and p99, and the largest " \
                    "input-response p95 of any action kind, across #{@list_of_runs.size} 3-minute sample game playtests " \
                    "(hosted_runner_calibration.json) times #{HEADROOM}, rounded up to 0.1 ms, never below the strict default. " \
                    "Dropped frames are not judged on hosted runners.",
          "calibrated" => true,
          "frame_work_p95_ms" => ceiling("frame_work_p95_ms"),
          "frame_work_p99_ms" => ceiling("frame_work_p99_ms"),
          "input_response_p95_ms" => response_ceiling,
        }
        self
      end

      private

      def ceiling(key)
        list = @list_of_runs.map { |run| run[key] }
        raise Refusal, "a calibration run has no #{key}" unless list.all? { |value| value.is_a?(Numeric) }
        headroom_ceiling(list.max, key)
      end

      # The largest response p95 of any action kind in any run.
      def response_ceiling
        list = @list_of_runs.map do |run|
          by_kind = run["input_response_p95_ms_by_kind"]
          list_of_p95 = by_kind.is_a?(Hash) ? by_kind.values.select { |value| value.is_a?(Numeric) } : []
          raise Refusal, "a calibration run has no input_response_p95_ms_by_kind" if list_of_p95.empty?
          list_of_p95.max
        end
        headroom_ceiling(list.max, "input_response_p95_ms")
      end

      def headroom_ceiling(largest, key)
        [(largest * HEADROOM * 10).ceil / 10.0, @default_budget.fetch(key)].max
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    mode = arguments.shift
    case mode
    when "report"
      label = AmberGameKit::Tooling.take_option(arguments, "--label", "")
      path = arguments.shift or raise AmberGameKit::Tooling::Refusal, "usage: hosted_runner_calibration.rb report RUN.json [--label NAME]"
      summary = AmberGameKit::Tooling::SummarizeCalibrationRun.new(run: AmberGameKit::Tooling.read_json(path), label: label).perform.summary
      puts "CALIBRATION #{JSON.generate(summary)}"
    when "ceilings"
      path = arguments.shift or raise AmberGameKit::Tooling::Refusal, "usage: hosted_runner_calibration.rb ceilings CALIBRATION.json"
      default_budget = AmberGameKit::Tooling.read_json(File.join(AmberGameKit::Tooling::KIT_ROOT, "tooling", "budgets", "default.json"))
      calibration = AmberGameKit::Tooling.read_json(path)
      puts JSON.pretty_generate(AmberGameKit::Tooling::CeilingsFromCalibration.new(
        list_of_runs: calibration.fetch("list_of_runs"), default_budget: default_budget
      ).perform.hosted_budget)
    else
      raise AmberGameKit::Tooling::Refusal, "give report or ceilings"
    end
  end
end

#!/usr/bin/ruby
# Checks one playtest run file against the performance budget.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/budget_check.rb build/playtest/<run>.json \
#     [--budget config/performance_budget.json] [--runner hosted]
#
# The budget is the kit's tooling/budgets/default.json. A game's budget file
# (config/performance_budget.json when present, or --budget) may only tighten
# a number: lower for a ceiling, higher for input_response_min_samples_per_kind;
# a loosened number is refused. On --runner hosted, tooling/budgets/hosted_runner.json
# replaces the frame-work and input-response p95 ceilings (the hosted runner
# draws at about 30 fps) and dropped frames are not judged. The strict kit
# default stays the reference runner's budget.
#
# Prints a table (measure, value, budget, pass) and exits 1 naming every
# missed measure; a measure the run file lacks is a miss.
#
# A Mac playtest report (report_format amber_game_kit.mac_playtest/1, written by
# the app under tooling/mac_playtest.rb) is held to tooling/budgets/mac.json,
# which a game may tighten with config/mac_performance_budget.json: frame work
# p95, recorder drops, input-to-visible p95 and sample count, rendered frames
# against the wall clock, run length, stills, and memory growth judged as a
# least-squares slope over every sample from 20 s, for the live heap and the
# resident footprint both.
require_relative "kit_tooling"

module AmberGameKit
  module Tooling
    # The budget a run is held to: the kit default, tightened by the game,
    # with the hosted ceilings swapped in on hosted runners.
    class BudgetForRun
      LIST_OF_KEYS = %w[frame_work_p95_ms frame_work_p99_ms dropped_frames_max_percent input_response_p95_ms
                        input_response_min_samples_per_kind wasm_memory_peak_max_bytes first_load_max_bytes resume_max_ms].freeze
      # Keys where a bigger number is the stricter one.
      LIST_OF_FLOOR_KEYS = %w[input_response_min_samples_per_kind].freeze
      LIST_OF_HOSTED_KEYS = %w[frame_work_p95_ms frame_work_p99_ms input_response_p95_ms].freeze

      attr_reader :limit_by_key

      def initialize(default_budget:, game_budget: nil, hosted_budget: nil, is_hosted: false)
        @default_budget = default_budget
        @game_budget = game_budget || {}
        @hosted_budget = hosted_budget || {}
        @is_hosted = is_hosted
      end

      def perform
        @limit_by_key = {}
        LIST_OF_KEYS.each do |key|
          raise Refusal, "the kit default budget has no #{key}" unless @default_budget[key].is_a?(Numeric)
          @limit_by_key[key] = @default_budget[key]
        end
        @game_budget.each do |key, value|
          next if key.start_with?("note")
          raise Refusal, "the game budget names #{key}, which is not a budget measure" unless LIST_OF_KEYS.include?(key)
          raise Refusal, "the game budget's #{key} is not a number" unless value.is_a?(Numeric)
          is_looser = LIST_OF_FLOOR_KEYS.include?(key) ? value < @limit_by_key[key] : value > @limit_by_key[key]
          raise Refusal, "the game budget loosens #{key} (#{value} against the kit's #{@limit_by_key[key]}); a game may only tighten" if is_looser
          @limit_by_key[key] = value
        end
        if @is_hosted
          LIST_OF_HOSTED_KEYS.each do |key|
            raise Refusal, "hosted_runner.json has no #{key}" unless @hosted_budget[key].is_a?(Numeric)
            @limit_by_key[key] = @hosted_budget[key]
          end
        end
        self
      end

      def hosted?
        @is_hosted
      end
    end

    # One row of the table.
    class BudgetLine
      attr_reader :measure, :value, :budget, :verdict

      # verdict is "pass", "fail" or "skip".
      def initialize(measure, value, budget, verdict)
        @measure = measure
        @value = value
        @budget = budget
        @verdict = verdict
      end

      def missed?
        @verdict == "fail"
      end
    end

    # Holds one run file's numbers against a BudgetForRun.
    class CheckRunAgainstBudget
      LIST_OF_ACTION_KINDS = %w[axis2 axis1 button tap_target].freeze
      DROPPED_FRAME_FACTOR = 1.5

      attr_reader :list_of_lines

      def initialize(run:, budget:)
        @run = run
        @budget = budget
      end

      def perform
        @list_of_lines = []
        probe = @run["probe"].is_a?(Hash) ? @run["probe"] : {}
        limit = @budget.limit_by_key
        frame_work = numbers(probe["frame_work_ms"])
        ceiling("frame_work_p95_ms", Tooling.percentile(frame_work, 0.95), limit["frame_work_p95_ms"])
        ceiling("frame_work_p99_ms", Tooling.percentile(frame_work, 0.99), limit["frame_work_p99_ms"])
        if @budget.hosted?
          @list_of_lines << BudgetLine.new("dropped_frames_percent", dropped_frames_percent(probe), "not judged on hosted runners", "skip")
        else
          ceiling("dropped_frames_percent", dropped_frames_percent(probe), limit["dropped_frames_max_percent"])
        end
        @list_of_lines << BudgetLine.new("long_animation_frames_over_16.7_ms", probe["long_animation_frame_over_budget_count"],
                                         "reported", "skip")
        check_input_response(probe, limit)
        ceiling("wasm_memory_peak_bytes", wasm_memory_peak(probe), limit["wasm_memory_peak_max_bytes"])
        ceiling("first_load_bytes", @run["transferred_bytes_before_first_playable"], limit["first_load_max_bytes"])
        ceiling("resume_ms", @run["resume_ms"], limit["resume_max_ms"])
        check_soak_minutes
        self
      end

      def list_of_missed_lines
        @list_of_lines.select(&:missed?)
      end

      def passed?
        list_of_missed_lines.empty?
      end

      def table
        rows = [%w[measure value budget pass]] + @list_of_lines.map do |line|
          [line.measure, format_value(line.value), line.budget.to_s, line.verdict]
        end
        widths = rows.transpose.map { |column| column.map(&:size).max }
        rows.map { |row| row.each_with_index.map { |cell, index| cell.ljust(widths[index]) }.join("  ").rstrip }.join("\n")
      end

      private

      def numbers(list)
        list.is_a?(Array) ? list.select { |value| value.is_a?(Numeric) } : []
      end

      def ceiling(measure, value, limit)
        verdict = value.is_a?(Numeric) && value <= limit ? "pass" : "fail"
        @list_of_lines << BudgetLine.new(measure, value.nil? ? "missing" : value, "<= #{limit}", verdict)
      end

      # Intervals longer than 1.5 times the median interval, as a percent of all.
      def dropped_frames_percent(probe)
        intervals = numbers(probe["frame_interval_ms"])
        return nil if intervals.empty?
        median = Tooling.percentile(intervals, 0.5)
        dropped = intervals.count { |interval| interval > median * DROPPED_FRAME_FACTOR }
        (dropped * 100.0 / intervals.size).round(3)
      end

      def wasm_memory_peak(probe)
        list = [probe["wasm_memory_peak_bytes"], probe["wasm_memory_bytes"]]
        list += (@run["soak_minutes"] || []).map { |minute| minute["wasm_memory_bytes"] } if @run["soak_minutes"].is_a?(Array)
        numbers(list).max
      end

      # p95 and sample count for each action kind the game declares and each
      # kind that has samples.
      def check_input_response(probe, limit)
        samples = probe["list_of_response_samples"].is_a?(Array) ? probe["list_of_response_samples"] : []
        list_of_kinds = (Array(@run["declared_action_kinds"]) + samples.map { |sample| sample["action_kind"] }).compact.uniq
        if list_of_kinds.empty?
          @list_of_lines << BudgetLine.new("input_response_samples", 0, ">= #{limit["input_response_min_samples_per_kind"]} per kind", "fail")
          return
        end
        list_of_kinds.sort_by { |kind| LIST_OF_ACTION_KINDS.index(kind) || 99 }.each do |kind|
          list_of_ms = samples.select { |sample| sample["action_kind"] == kind }.map { |sample| sample["response_ms"] }.select { |value| value.is_a?(Numeric) }
          minimum = limit["input_response_min_samples_per_kind"]
          @list_of_lines << BudgetLine.new("input_response_samples[#{kind}]", list_of_ms.size, ">= #{minimum}", list_of_ms.size >= minimum ? "pass" : "fail")
          ceiling("input_response_p95_ms[#{kind}]", Tooling.percentile(list_of_ms, 0.95), limit["input_response_p95_ms"])
        end
      end

      def check_soak_minutes
        minutes = @run["soak_minutes"]
        return unless minutes.is_a?(Array)
        unresponsive = minutes.count { |minute| minute["responsive"] != true }
        @list_of_lines << BudgetLine.new("soak_unresponsive_minutes", unresponsive, "== 0", unresponsive.zero? && minutes.any? ? "pass" : "fail")
      end

      def format_value(value)
        value.is_a?(Float) ? value.round(3).to_s : value.to_s
      end
    end

    # The Mac budget: tooling/budgets/mac.json, tightened by the game.
    class MacBudgetForRun
      LIST_OF_KEYS = %w[frame_work_p95_ms recorder_dropped_max_percent input_to_visible_p95_ms input_to_visible_min_samples
                        memory_growth_max_percent rendered_frames_min_percent run_min_seconds stills_min_count].freeze
      LIST_OF_FLOOR_KEYS = %w[input_to_visible_min_samples rendered_frames_min_percent run_min_seconds stills_min_count].freeze

      attr_reader :limit_by_key

      def initialize(default_budget:, game_budget: nil)
        @default_budget = default_budget
        @game_budget = game_budget || {}
      end

      def perform
        @limit_by_key = {}
        LIST_OF_KEYS.each do |key|
          raise Refusal, "the kit Mac budget has no #{key}" unless @default_budget[key].is_a?(Numeric)
          @limit_by_key[key] = @default_budget[key]
        end
        @game_budget.each do |key, value|
          next if key.start_with?("note")
          raise Refusal, "the game Mac budget names #{key}, which is not a Mac budget measure" unless LIST_OF_KEYS.include?(key)
          raise Refusal, "the game Mac budget's #{key} is not a number" unless value.is_a?(Numeric)
          is_looser = LIST_OF_FLOOR_KEYS.include?(key) ? value < @limit_by_key[key] : value > @limit_by_key[key]
          raise Refusal, "the game Mac budget loosens #{key} (#{value} against the kit's #{@limit_by_key[key]}); a game may only tighten" if is_looser
          @limit_by_key[key] = value
        end
        self
      end
    end

    # Growth of one memory measure over a run, from a least-squares line
    # through every sample at or after the warm-up: the fitted rise from the
    # first such sample to the last, as a percent of the fitted first value.
    # Nil (a miss) with fewer than 3 samples or a zero or missing value.
    class MemorySlope
      WARM_UP_MS = 20_000

      def initialize(list_of_samples, measure)
        @list_of_samples = list_of_samples
        @measure = measure
      end

      def growth_percent
        points = @list_of_samples.select { |sample| sample.is_a?(Hash) && sample["at_ms"].is_a?(Numeric) && sample["at_ms"] >= WARM_UP_MS }
        return nil if points.size < 3
        values = points.map { |sample| sample[@measure] }
        return nil unless values.all? { |value| value.is_a?(Numeric) && value > 0 }
        times = points.map { |sample| sample["at_ms"].to_f }
        mean_time = times.sum / times.size
        mean_value = values.sum.to_f / values.size
        spread = times.map { |time| (time - mean_time)**2 }.sum
        return nil if spread.zero?
        slope = times.zip(values).map { |time, value| (time - mean_time) * (value - mean_value) }.sum / spread
        start = mean_value + slope * (times.first - mean_time)
        return nil unless start > 0
        (slope * (times.last - times.first) / start * 100.0).round(3)
      end
    end

    # Holds a Mac playtest report against a MacBudgetForRun (same table and lines as the browser check).
    class CheckMacPlaytestAgainstBudget < CheckRunAgainstBudget
      def initialize(run:, budget:, frames_per_second: 60)
        super(run: run, budget: budget)
        @frames_per_second = frames_per_second
      end

      def perform
        @list_of_lines = []
        limit = @budget.limit_by_key
        frames = @run["frames"].is_a?(Hash) ? @run["frames"] : {}
        wall_seconds = @run["wall_clock_seconds"]
        rendered = frames["rendered"]
        ceiling("frame_work_p95_ms", @run.dig("frame_work_ms", "p95"), limit["frame_work_p95_ms"])
        ceiling("recorder_dropped_percent", share_percent(frames["dropped_by_recorder"], rendered), limit["recorder_dropped_max_percent"])
        ceiling("input_to_visible_p95_ms", @run.dig("input_to_rendered_ms", "p95"), limit["input_to_visible_p95_ms"])
        floor("input_to_visible_samples", @run.dig("input_to_rendered_ms", "count"), limit["input_to_visible_min_samples"])
        report("input_to_visible_max_ms", @run.dig("input_to_rendered_ms", "max"))
        expected_frames = wall_seconds.is_a?(Numeric) ? wall_seconds * @frames_per_second : nil
        floor("rendered_frames_percent", share_percent(rendered, expected_frames), limit["rendered_frames_min_percent"])
        floor("run_seconds", wall_seconds, limit["run_min_seconds"])
        floor("stills_written", frames["stills_written"], limit["stills_min_count"])
        samples = Array(@run["list_of_memory_samples"])
        ceiling("live_heap_growth_percent", MemorySlope.new(samples, "live_heap_bytes").growth_percent, limit["memory_growth_max_percent"])
        ceiling("resident_growth_percent", MemorySlope.new(samples, "resident_kib").growth_percent, limit["memory_growth_max_percent"])
        report("frame_interval_p95_ms", @run.dig("frame_interval_ms", "p95"))
        report("hitches_over_25_ms", @run.dig("frame_interval_ms", "hitches_over_25_ms"))
        report("dropped_physics_steps", @run["dropped_physics_steps"])
        self
      end

      private

      def share_percent(part, whole)
        return nil unless part.is_a?(Numeric) && whole.is_a?(Numeric) && whole > 0
        (part * 100.0 / whole).round(3)
      end

      def floor(measure, value, limit)
        verdict = value.is_a?(Numeric) && value >= limit ? "pass" : "fail"
        @list_of_lines << BudgetLine.new(measure, value.nil? ? "missing" : value, ">= #{limit}", verdict)
      end

      def report(measure, value)
        @list_of_lines << BudgetLine.new(measure, value.nil? ? "missing" : value, "reported", "skip")
      end
    end

    MAC_REPORT_FORMAT_PREFIX = "amber_game_kit.mac_playtest/".freeze

    # The command line: reads the files, builds the budget, prints the table.
    class BudgetCheckCommand
      def initialize(list_of_arguments, game_root:, kit_root: KIT_ROOT, output: $stdout)
        @list_of_arguments = list_of_arguments.dup
        @game_root = game_root
        @kit_root = kit_root
        @output = output
      end

      # Answers the check (the caller decides the exit status).
      def perform
        budget_path = Tooling.take_option(@list_of_arguments, "--budget")
        runner = Tooling.take_option(@list_of_arguments, "--runner", "reference")
        raise Refusal, "--runner takes hosted, reference or local" unless %w[hosted reference local].include?(runner)
        run_path = @list_of_arguments.shift or raise Refusal, "usage: budget_check.rb <run.json> [--budget FILE] [--runner hosted]"
        run = Tooling.read_json(File.expand_path(run_path, @game_root))
        return check_mac_report(run, budget_path) if run["report_format"].to_s.start_with?(MAC_REPORT_FORMAT_PREFIX)

        budget_path ||= File.join(@game_root, "config", "performance_budget.json")
        game_budget = File.exist?(budget_path) ? Tooling.read_json(budget_path) : nil
        budgets_dir = File.join(@kit_root, "tooling", "budgets")
        budget = BudgetForRun.new(
          default_budget: Tooling.read_json(File.join(budgets_dir, "default.json")),
          game_budget: game_budget,
          hosted_budget: runner == "hosted" ? Tooling.read_json(File.join(budgets_dir, "hosted_runner.json")) : nil,
          is_hosted: runner == "hosted"
        ).perform
        check = CheckRunAgainstBudget.new(run: run, budget: budget).perform
        print_verdict(check, runner)
      end

      private

      def print_verdict(check, runner)
        @output.puts(check.table)
        if check.passed?
          @output.puts("budget: PASS (#{runner} runner)")
        else
          check.list_of_missed_lines.each do |line|
            @output.puts("MISSED #{line.measure}: #{line.value} (budget #{line.budget})")
          end
          @output.puts("budget: FAIL, #{check.list_of_missed_lines.size} missed (#{runner} runner)")
        end
        check
      end

      # A Mac playtest report: tooling/budgets/mac.json, tightened by config/mac_performance_budget.json.
      def check_mac_report(run, budget_path)
        budget_path ||= File.join(@game_root, "config", "mac_performance_budget.json")
        budget = MacBudgetForRun.new(
          default_budget: Tooling.read_json(File.join(@kit_root, "tooling", "budgets", "mac.json")),
          game_budget: File.exist?(budget_path) ? Tooling.read_json(budget_path) : nil
        ).perform
        config_path = File.join(@game_root, "config", "mac_app.json")
        frames_per_second = File.exist?(config_path) ? Tooling.read_json(config_path).fetch("frames_per_second", 60) : 60
        print_verdict(CheckMacPlaytestAgainstBudget.new(run: run, budget: budget, frames_per_second: frames_per_second).perform, "mac")
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    check = AmberGameKit::Tooling::BudgetCheckCommand.new(arguments, game_root: game_root).perform
    exit(check.passed? ? 0 : 1)
  end
end

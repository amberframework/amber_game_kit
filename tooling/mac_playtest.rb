# The Mac playtest (reports/week-relay-2026-11-28/GK8/mac-design.md section 10).
# Runs on a Mac mini through cluster-pool, never on a laptop someone is using:
# it opens the app's window. From the game's root:
#
#   cluster-pool dispatch --on m4-mini-02 --label "mac playtest" --cores 4 --ram 4 --storage 2 --time 15m \
#     --result build/mac_playtest -- /usr/bin/ruby lib/amber_game_kit/tooling/mac_playtest.rb "build/mac/<Name>.app"
#
# (the kit's sample game: --game-root sample_game, or run from sample_game/ as ../tooling/mac_playtest.rb).
# The bundle id and executable name come from the game's config/mac_app.json.
# Writes build/mac_playtest/: playtest.json, save_check.json, the movie and
# its stills, the app logs and verdict.json; exits 1 when a stage, the save
# check or a budget (tooling/budget_check.rb, Mac budgets) misses.
# MAC_PLAYTEST_APP_ENV="NSZombieEnabled=YES" passes environment to the app for a diagnostic run.
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "stringio"
require_relative "kit_tooling"
require_relative "budget_check"

module AmberGameKit
  module Tooling
    # Judges a finished Mac playtest's own outcomes: the stages, the movie and
    # the relaunch's save check. The budgets are budget_check.rb's.
    class JudgeMacPlaytestRun
      SMALLEST_MOVIE_BYTES = 100_000

      attr_reader :list_of_misses

      def initialize(report:, save_check:, movie_path:)
        @report = report
        @save_check = save_check
        @movie_path = movie_path
      end

      def perform
        @list_of_misses = []
        list_of_stages = Array(@report["list_of_stage_results"])
        list_of_stages.each { |stage| @list_of_misses << "stage #{stage["stage"]}: #{stage["detail"]}" unless stage["passed"] }
        expected = @report["expected_stage_count"].to_i
        @list_of_misses << "only #{list_of_stages.size} of #{expected} stages ran" if list_of_stages.size < expected || expected.zero?
        @list_of_misses << "the movie is missing or empty" unless File.size?(@movie_path).to_i > SMALLEST_MOVIE_BYTES
        check_save
        self
      end

      def passed?
        @list_of_misses.empty?
      end

      private

      def check_save
        if @save_check.nil?
          @list_of_misses << "the relaunch wrote no save check report"
          return
        end
        written = @report["save_fingerprint"].to_s
        loaded = @save_check["loaded_save_fingerprint"].to_s
        @list_of_misses << "run 1 recorded no save fingerprint" if written.empty?
        @list_of_misses << "the relaunch loaded #{loaded.inspect}; run 1 saved #{written.inspect}" unless !written.empty? && loaded == written
      end
    end

    # The relay socket slot table's pure-C spec (mac/native/spec/relay_table_spec.c):
    # no window, no network. Kit CI runs it too; the playtest preflight runs it
    # so a playtest never starts on a shim whose slot bookkeeping is broken.
    class RunRelayTableSpec
      def initialize(kit_root: File.expand_path("..", __dir__))
        @native = File.join(kit_root, "mac", "native")
      end

      def perform
        Dir.mktmpdir("relay_table_spec") do |dir|
          binary = File.join(dir, "relay_table_spec")
          output, status = Open3.capture2e("clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", @native,
                                           File.join(@native, "game_shell_relay_table.c"),
                                           File.join(@native, "spec", "relay_table_spec.c"), "-o", binary)
          raise Refusal, "the relay table spec did not compile:\n#{output}" unless status.success?
          output, status = Open3.capture2e(binary)
          raise Refusal, "the relay table spec failed:\n#{output}" unless status.success?
          output.strip
        end
      end
    end

    class RunMacPlaytest
      OUT_FOLDER = File.join("build", "mac_playtest")

      def initialize(list_of_arguments)
        arguments = list_of_arguments.dup
        @game_root = Tooling.take_game_root(arguments)
        app = arguments.shift or raise Refusal, "usage: mac_playtest.rb PATH.app [--game-root DIR]"
        raise Refusal, "unexpected #{arguments.join(" ")}" unless arguments.empty?
        @app_path = File.expand_path(app, @game_root)
        @config = Tooling.read_json(File.join(@game_root, "config", "mac_app.json"))
        @out = File.join(@game_root, OUT_FOLDER)
      end

      def perform
        preflight
        FileUtils.rm_rf(@out)
        FileUtils.mkdir_p(@out)
        # The playtest's save lives in its own folder, so the user's Application Support copy is never touched.
        @save_root = File.join(@out, "save_root")
        movie = File.join(@out, "#{@config.fetch("executable_name")}_mac.mp4")
        report_path = File.join(@out, "playtest.json")
        save_check_path = File.join(@out, "save_check.json")
        launch("--playtest", "--record", movie, "--report", report_path, "--save-root", @save_root)
        launch("--check-save", "--report", save_check_path, "--save-root", @save_root)
        raise Refusal, "the app wrote no report" unless File.exist?(report_path)
        report = Tooling.read_json(report_path)
        save_check = File.exist?(save_check_path) ? Tooling.read_json(save_check_path) : nil
        judged = JudgeMacPlaytestRun.new(report: report, save_check: save_check, movie_path: movie).perform
        budget_output = StringIO.new
        budget = BudgetCheckCommand.new([report_path], game_root: @game_root, output: budget_output).perform
        puts budget_output.string
        list_of_misses = judged.list_of_misses + budget.list_of_missed_lines.map { |line| "budget #{line.measure}: #{line.value} (#{line.budget})" }
        File.write(File.join(@out, "verdict.json"), JSON.pretty_generate(
          "passed" => list_of_misses.empty?, "misses" => list_of_misses, "app" => @app_path,
          "bundle_identifier" => @config.fetch("bundle_identifier"), "budget_table" => budget.table
        ) + "\n")
        puts(list_of_misses.empty? ? "Mac playtest passed" : "Mac playtest missed:\n  #{list_of_misses.join("\n  ")}")
        list_of_misses.empty?
      end

      private

      def preflight
        console_user = `stat -f %Su /dev/console`.strip
        raise Refusal, "the console belongs to #{console_user}, not #{ENV["USER"]}: the window would open nowhere" unless console_user == ENV["USER"]
        raise Refusal, "no display is online" unless `system_profiler SPDisplaysDataType 2>/dev/null`.include?("Online: Yes")
        raise Refusal, "#{@app_path} is missing" unless File.directory?(@app_path)
        bundle_id = `/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "#{File.join(@app_path, "Contents", "Info.plist")}" 2>/dev/null`.strip
        wanted = @config.fetch("bundle_identifier")
        raise Refusal, "#{@app_path} is #{bundle_id.inspect}; config/mac_app.json names #{wanted}" unless bundle_id == wanted
        RunRelayTableSpec.new.perform
      end

      # caffeinate wakes the display and keeps it and the Mac awake while the app runs; open -W waits for the app to quit.
      # The app's own log lines go to <out>/app_<run>.log.
      def launch(*list_of_arguments)
        log = File.join(@out, "app_#{list_of_arguments.first.delete("-")}.log")
        output, status = Open3.capture2e("caffeinate", "-d", "-i", "-u", "open", "-W", "-n", "--stdout", log, "--stderr", log,
                                         *list_of_app_environment, @app_path, "--args", *list_of_arguments)
        raise Refusal, "the app did not run (#{list_of_arguments.first}):\n#{output}" unless status.success?
      end

      def list_of_app_environment
        ENV.fetch("MAC_PLAYTEST_APP_ENV", "").split.flat_map { |pair| ["--env", pair] }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    exit(AmberGameKit::Tooling::RunMacPlaytest.new(ARGV).perform ? 0 : 1)
  end
end

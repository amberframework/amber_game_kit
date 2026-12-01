#!/usr/bin/ruby
# The merge gate a game's branch passes before it merges (design section 7):
#   1. verify_toolchain.rb;
#   2. every playtest in config/tooling.json list_of_playtest_steps, 3 minutes
#      each on the reference phone profile (playtest.rb --serve);
#   3. budget_check.rb on the first playtest's 3-minute run;
#   4. the 60-minute tap soak on the reference runner, m4-mini-02, through
#      `cluster-pool dispatch` (tap_soak.rb --serve, evidence copied back);
# then writes build/merge_gate/<commit>.json, the receipt deploy.rb checks.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/merge_gate.rb [--game-root DIR] [--allow-chrome-override]
#
# A tree with uncommitted changes is refused: the receipt names one commit.
# AMBER_GAME_KIT_CHROME (another Chrome binary for the playtests) is refused
# unless --allow-chrome-override is given; either way the receipt records it
# under "chrome_override" (null when unset), and deploy.rb refuses a receipt
# with a non-null chrome_override unless it too is given --allow-chrome-override.
require_relative "kit_tooling"
require "fileutils"
require "time"

module AmberGameKit
  module Tooling
    REFERENCE_RUNNER_MAC = "m4-mini-02".freeze

    # Runs the gate; runner: ->(list_of_words, chdir) { success? }.
    class PassMergeGate
      attr_reader :receipt

      def initialize(game_root:, kit_root:, commit:, config:, runner: nil, output: $stdout, env: ENV, is_chrome_override_allowed: false)
        @chrome_override = env["AMBER_GAME_KIT_CHROME"].to_s
        @is_chrome_override_allowed = is_chrome_override_allowed
        @game_root = game_root
        @kit_root = kit_root
        @commit = commit
        @config = config
        @runner = runner || ->(words, chdir) { system(*words, chdir: chdir) }
        @output = output
      end

      def perform
        raise Refusal, "no git commit in #{@game_root}" if @commit.to_s.empty?
        list_of_steps = Array(@config["list_of_playtest_steps"])
        raise Refusal, "config/tooling.json lists no playtest steps" if list_of_steps.empty?
        if !@chrome_override.empty? && !@is_chrome_override_allowed
          raise Refusal, "AMBER_GAME_KIT_CHROME=#{@chrome_override} is set; the merge gate measures with the pinned Chrome for Testing " \
                         "(unset it, or pass --allow-chrome-override to record the override in the receipt)"
        end
        @receipt = { "commit" => @commit, "started_utc" => Time.now.utc.iso8601, "list_of_playtests" => [],
                     "chrome_override" => @chrome_override.empty? ? nil : @chrome_override }
        @receipt["toolchain_verified"] = tool("verify_toolchain.rb")
        list_of_steps.each_with_index do |steps, index|
          run_name = "merge-gate-#{@commit[0, 12]}-#{index}"
          is_passed = @receipt["toolchain_verified"] && tool("playtest.rb", "--steps", steps, "--minutes", "3", "--runner", "reference", "--run", run_name, "--serve")
          @receipt["list_of_playtests"] << { "steps" => steps, "run_file" => "build/playtest/#{run_name}.json", "passed" => is_passed }
        end
        budget_run = @receipt["list_of_playtests"].first["run_file"]
        @receipt["budget"] = { "run_file" => budget_run,
                               "passed" => File.exist?(File.join(@game_root, budget_run)) && tool("budget_check.rb", budget_run) }
        @receipt["soak"] = soak_on_reference_runner if @receipt["toolchain_verified"]
        @receipt["passed"] = @receipt["toolchain_verified"] == true && @receipt["list_of_playtests"].all? { |run| run["passed"] } &&
                             @receipt["budget"]["passed"] == true && @receipt.dig("soak", "passed") == true
        @receipt["utc"] = Time.now.utc.iso8601
        path = File.join(@game_root, "build", "merge_gate", "#{@commit}.json")
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.pretty_generate(@receipt) + "\n")
        @output.puts("merge gate #{@receipt["passed"] ? "PASSED" : "FAILED"}: #{path}")
        self
      end

      private

      # The folder the tools run in, and the tool path and --game-root from there.
      def tool_words(name, *list_of_arguments)
        if inside?(@kit_root, @game_root)
          [@game_root, ["/usr/bin/ruby", relative(File.join(@kit_root, "tooling", name), @game_root), *list_of_arguments]]
        elsif inside?(@game_root, @kit_root)
          [@kit_root, ["/usr/bin/ruby", File.join("tooling", name), "--game-root", relative(@game_root, @kit_root), *list_of_arguments]]
        else
          [@game_root, ["/usr/bin/ruby", File.join(@kit_root, "tooling", name), *list_of_arguments]]
        end
      end

      def tool(name, *list_of_arguments)
        chdir, words = tool_words(name, *list_of_arguments)
        @output.puts("merge gate: #{words.join(" ")}")
        @runner.call(words, chdir) ? true : false
      end

      def soak_on_reference_runner
        evidence = "build/soak/merge-gate-#{@commit[0, 12]}"
        checkout = File.join(@game_root, "build", "soak_checkout.json")
        FileUtils.mkdir_p(File.dirname(checkout))
        File.write(checkout, JSON.generate("head" => @commit, "dirty" => false))
        chdir, words = tool_words("tap_soak.rb", "--minutes", "60", "--serve", "--evidence", evidence)
        evidence_from_chdir = chdir == @game_root ? evidence : File.join(relative(@game_root, chdir), evidence)
        checkout_from_chdir = chdir == @game_root ? "build/soak_checkout.json" : File.join(relative(@game_root, chdir), "build/soak_checkout.json")
        dispatch = ["cluster-pool", "dispatch", "--label", "#{@config["game"] || File.basename(@game_root)} 60-minute soak #{@commit[0, 7]}",
                    "--cores", "2", "--ram", "4", "--storage", "2", "--time", "80m", "--wait", "2h", "--on", REFERENCE_RUNNER_MAC,
                    "--result", evidence_from_chdir, "--", "env", "AMBER_GAME_KIT_SOAK_CHECKOUT=#{checkout_from_chdir}", *words]
        @output.puts("merge gate: #{dispatch.join(" ")}")
        is_dispatched = @runner.call(dispatch, chdir) ? true : false
        summary_line = File.exist?(File.join(@game_root, evidence, "soak.jsonl")) ? File.readlines(File.join(@game_root, evidence, "soak.jsonl")).last : nil
        summary = summary_line ? (JSON.parse(summary_line) rescue {}) : {}
        { "runner" => REFERENCE_RUNNER_MAC, "evidence" => evidence, "dispatched" => is_dispatched,
          "passed" => is_dispatched && summary["summary"] == true && summary["passed"] == true && summary["minutes"].to_i >= 60,
          "summary" => summary }
      end

      def inside?(inner, outer)
        File.expand_path(inner).start_with?(File.expand_path(outer) + "/")
      end

      def relative(path, base)
        File.expand_path(path).sub(File.expand_path(base) + "/", "")
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    is_chrome_override_allowed = AmberGameKit::Tooling.take_flag?(arguments, "--allow-chrome-override")
    raise AmberGameKit::Tooling::Refusal, "#{game_root} has uncommitted changes; commit first so the receipt names what was tested" if AmberGameKit::Tooling.git_dirty?(game_root)
    gate = AmberGameKit::Tooling::PassMergeGate.new(game_root: game_root, kit_root: AmberGameKit::Tooling::KIT_ROOT,
                                                    commit: AmberGameKit::Tooling.git_head(game_root),
                                                    config: AmberGameKit::Tooling.game_tooling_config(game_root),
                                                    is_chrome_override_allowed: is_chrome_override_allowed).perform
    exit(gate.receipt["passed"] ? 0 : 1)
  end
end

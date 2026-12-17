#!/usr/bin/ruby
# Plays a game in headless Chrome on the reference phone and writes the run
# file budget_check.rb reads.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/playtest.rb --steps tooling/playtest_steps.rb \
#     [--url URL] [--minutes 3] [--runner local|reference|hosted] [--run NAME] [--serve]
#
# The game supplies its steps as a Ruby class (a subclass of
# AmberGameKit::Tooling::PlaytestSteps); the runner owns Chrome, the phones,
# the checks and the numbers:
# 1. opens the host phone on the reference profile and loads the game;
# 2. steps.start(phone) brings it to the first playable frame; the runner
#    sums the bytes Chrome received until the probe's first_playable_at_ms;
# 3. steps.play(phone, seconds) drives input for the play stretch;
# 4. collects window.amberGameKitProbe.report();
# 5. resume after a dropped socket: closes the page's WebSockets and times
#    until the probe reports the world drawn again;
# 6. resume after a reload: reloads the page and times until the world is
#    drawn again;
# 7. steps.after_measurement(phone) runs checks that open more phones (other
#    rooms, handoffs), after every number is taken, so their Chrome launches
#    never land in the measured frames;
# 8. writes build/playtest/<run>.json:
#    { game, kit_commit (the kit this tool runs from), kit_commit_pinned (the
#      game's shard.lock pin, or null), runner, probe, transferred_bytes_before_first_playable,
#      resume_ms (the slower of the two), resume_ms_by_cause, declared_action_kinds,
#      list_of_checks, minutes, utc }
# Exits 1 when any check failed. The budget is judged by budget_check.rb.
#
# --serve starts config/tooling.json serve_command first and stops it after;
# while it serves, steps may restart it (playtest.restart_server) to check
# that phones come back after a relay restart (design 5.4).
require_relative "kit_tooling"
require_relative "chrome_pipe"
require_relative "owned_process_group"
require "fileutils"
require "time"

module AmberGameKit
  module Tooling
    LIST_OF_PROBE_KEYS = %w[kit_probe_version frame_work_ms frame_interval_ms long_animation_frame_count
                            long_animation_frame_over_budget_count list_of_response_samples first_playable_at_ms
                            world_drawn_at_ms wasm_memory_bytes wasm_memory_peak_bytes].freeze
    PROBE_REPORT_SCRIPT = "window.amberGameKitProbe ? window.amberGameKitProbe.report() : null".freeze

    # A game's playtest steps subclass this. The runner makes one per run.
    class PlaytestSteps
      @list_of_registered = []
      class << self
        attr_reader :list_of_registered

        def inherited(subclass)
          super
          PlaytestSteps.list_of_registered << subclass
        end
      end

      attr_reader :playtest

      def initialize(playtest)
        @playtest = playtest
      end

      # The action kinds this game declares (axis2, axis1, button, tap_target);
      # budget_check.rb wants 30 samples of each.
      def list_of_declared_action_kinds
        []
      end

      # Brings the host phone to the first playable frame (start a game, close
      # the welcome). The runner then waits for the probe's first_playable.
      def start(_phone); end

      # Drives input for seconds (keyboard, touch, tilt through phone.tilt).
      def play(_phone, _seconds)
        raise NotImplementedError, "#{self.class} must define play(phone, seconds)"
      end

      # Called after the reload, before the runner waits for the world: a game
      # whose page asks "continue?" taps it here.
      def after_reload(_phone); end

      # Checks that open more phones (a second room, a handoff) run here,
      # after the probe report and both resume timings are taken: each extra
      # headless Chrome competes with the measured phone for the CPU, so
      # opening one inside the measured stretch shows up as dropped frames.
      def after_measurement(_phone); end

      # Drops the relay link; answers how many sockets it closed.
      def drop_link(phone)
        phone.drop_sockets
      end
    end

    # One check result.
    class PlaytestCheck
      attr_reader :name, :detail

      def initialize(name, is_passed, detail = nil)
        @name = name
        @is_passed = is_passed
        @detail = detail
      end

      def passed?
        @is_passed
      end

      def to_h
        { "name" => @name, "passed" => @is_passed, "detail" => @detail }
      end
    end

    # The handle steps use: phones and checks.
    class Playtest
      attr_reader :url, :list_of_checks, :list_of_phones

      def initialize(url:, phone_factory:, server: nil)
        @url = url
        @phone_factory = phone_factory
        @server = server
        @list_of_checks = []
        @list_of_phones = []
      end

      # True when the runner serves the game (--serve), so a step may restart it.
      def serving?
        !@server.nil?
      end

      # Stops the game's serve command and starts it again, answering once
      # the game answers at its url. Raises Refusal without --serve.
      def restart_server
        raise Refusal, "restarting the relay needs --serve" unless @server
        @server.restart
      end

      # A further phone on the reference profile (a guest or a TV), closed by the runner.
      def open_phone(label, **options)
        phone = @phone_factory.call(label, options)
        @list_of_phones << phone
        phone
      end

      def check(name, detail = nil)
        is_passed = begin
          yield ? true : false
        rescue StandardError => error
          detail = "#{error.class}: #{error.message[0, 300]}"
          false
        end
        @list_of_checks << PlaytestCheck.new(name, is_passed, detail)
        is_passed
      end

      # Checks *name* until the block is true or *timeout* passes. On a miss,
      # *detail* (when given) is called once and its answer is recorded after
      # the timeout, so a failure says what the page looked like.
      def eventually(name, timeout: 10, interval: 0.1, detail: nil)
        deadline = Time.now + timeout
        last_error = nil
        loop do
          begin
            return check(name) { true } if yield
          rescue StandardError => error
            last_error = error
          end
          break if Time.now > deadline
          sleep interval
        end
        missed = last_error ? "#{last_error.class}: #{last_error.message[0, 300]}" : "not true within #{timeout} s"
        if detail
          seen = begin
            detail.call
          rescue StandardError => error
            "#{error.class}: #{error.message[0, 300]}"
          end
          missed = "#{missed}; #{seen}"
        end
        @list_of_checks << PlaytestCheck.new(name, false, missed)
        false
      end

      def passed?
        @list_of_checks.all?(&:passed?)
      end
    end

    # Builds and writes the run file (the shape budget_check.rb reads).
    class PlaytestRunFile
      attr_reader :run_record

      def initialize(game:, kit_commit:, runner:, probe:, transferred_bytes_before_first_playable:, resume_ms_by_cause:,
                     declared_action_kinds:, list_of_checks:, minutes:, kit_commit_pinned: nil)
        @run_record = {
          "game" => game, "kit_commit" => kit_commit, "kit_commit_pinned" => kit_commit_pinned, "runner" => runner,
          "probe" => probe,
          "transferred_bytes_before_first_playable" => transferred_bytes_before_first_playable,
          "resume_ms" => slowest(resume_ms_by_cause),
          "resume_ms_by_cause" => resume_ms_by_cause,
          "declared_action_kinds" => declared_action_kinds,
          "list_of_checks" => list_of_checks.map(&:to_h),
          "minutes" => minutes,
          "utc" => Time.now.utc.iso8601,
        }
      end

      def perform
        raise Refusal, "runner must be hosted, reference or local" unless %w[hosted reference local].include?(@run_record["runner"])
        raise Refusal, "the probe report is missing" unless @run_record["probe"].is_a?(Hash)
        missing = LIST_OF_PROBE_KEYS - @run_record["probe"].keys
        raise Refusal, "the probe report lacks #{missing.join(", ")}" if missing.any?
        self
      end

      def write(path)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, JSON.pretty_generate(@run_record) + "\n")
        path
      end

      private

      # The slower resume; nil when either was not measured (a budget miss).
      def slowest(resume_ms_by_cause)
        list = resume_ms_by_cause.values
        list.empty? || list.any?(&:nil?) ? nil : list.max
      end
    end

    # Starts the game's serve command and stops it afterward.
    class ServeGameWhileRunning
      def initialize(game_root:, serve_command:, url:)
        @game_root = game_root
        @serve_command = serve_command
        @url = url
      end

      # Yields itself while the game is served, so the caller can restart it.
      def perform
        raise Refusal, "config/tooling.json has no serve_command" if Array(@serve_command).empty?
        start_serving("w")
        yield self
      ensure
        stop_serving
      end

      # Stops the serve command (TERM to its process group, as a deploy
      # does) and starts it again, appending to the same build/serve.log.
      def restart
        stop_serving
        start_serving("a")
      end

      private

      # The serve command runs in a process group this tool owns: it ends with
      # the tool on every exit path, a KILL of the tool included.
      def start_serving(log_mode)
        log = File.open(File.join(@game_root, "build", "serve.log"), log_mode) rescue File::NULL
        @serving = OwnedProcessGroup.start(Array(@serve_command), chdir: @game_root, out: log, err: log)
        @pid = @serving.pid
        log.close if log.is_a?(File)
        wait_until_served
      end

      # TERM to the serve command's whole group, then KILL after a grace.
      def stop_serving
        return unless @serving
        @serving.stop
        @serving = nil
        @pid = nil
      end

      def wait_until_served
        deadline = Time.now + 30
        until system("curl", "-fsS", "-o", File::NULL, "--max-time", "2", @url, out: File::NULL, err: File::NULL)
          raise Refusal, "the game did not answer at #{@url} within 30 s of its serve_command" if Time.now > deadline
          sleep 0.5
        end
      end
    end

    # The playtest itself.
    class PlayGameOnReferencePhone
      RESUME_TIMEOUT_SECONDS = 15

      attr_reader :run_file, :playtest
      # The ServeGameWhileRunning serving the game under --serve, else nil.
      attr_accessor :server

      def initialize(steps_class:, url:, minutes:, runner:, game:, kit_commit:, run_path:, kit_commit_pinned: nil, phone_factory: nil, output: $stdout)
        @steps_class = steps_class
        @url = url
        @minutes = minutes
        @runner = runner
        @game = game
        @kit_commit = kit_commit
        @kit_commit_pinned = kit_commit_pinned
        @run_path = run_path
        @phone_factory = phone_factory || ->(label, options) { ChromePipe.new(**{ profile: :reference_phone, label: label }.merge(options)) }
        @output = output
      end

      def perform
        @playtest = Playtest.new(url: @url, phone_factory: @phone_factory, server: @server)
        steps = @steps_class.new(@playtest)
        phone = @playtest.open_phone("host")
        begin
          phone.navigate(@url)
          @playtest.eventually("the page installs the performance probe", timeout: 30) { phone.eval("Boolean(window.amberGameKitProbe)") }
          steps.start(phone)
          first_playable_ms = wait_for_probe(phone, "first_playable_at_ms", timeout: 60)
          @playtest.check("the probe reports the first playable frame") { first_playable_ms }
          transferred = first_playable_ms && phone.transferred_bytes_before((phone.eval("performance.timeOrigin") + first_playable_ms) / 1000.0)
          @output.puts("first playable at #{first_playable_ms} ms after #{transferred} bytes; playing #{@minutes} min")
          steps.play(phone, (@minutes * 60).round)
          probe = phone.eval(PROBE_REPORT_SCRIPT)
          resume_ms_by_cause = {
            "after_socket_drop" => resume_after_socket_drop(steps, phone),
            "after_reload" => resume_after_reload(steps, phone),
          }
          steps.after_measurement(phone)
          @playtest.check("no page exceptions", phone.console_lines.grep(/EXCEPTION/).first(3).join("\n")) { phone.console_lines.grep(/EXCEPTION/).empty? }
          @run_file = PlaytestRunFile.new(
            game: @game, kit_commit: @kit_commit, kit_commit_pinned: @kit_commit_pinned, runner: @runner, probe: probe,
            transferred_bytes_before_first_playable: transferred, resume_ms_by_cause: resume_ms_by_cause,
            declared_action_kinds: steps.list_of_declared_action_kinds, list_of_checks: @playtest.list_of_checks, minutes: @minutes
          ).perform
          @run_file.write(@run_path)
          @output.puts("wrote #{@run_path}")
        ensure
          @playtest.list_of_phones.each { |each_phone| each_phone.close rescue nil }
        end
        self
      end

      private

      def wait_for_probe(phone, key, timeout:, after: nil)
        deadline = Time.now + timeout
        loop do
          value = phone.eval("(() => { const report = window.amberGameKitProbe && window.amberGameKitProbe.report(); return report ? report.#{key} : null; })()") rescue nil
          return value if value && (after.nil? || value > after)
          return nil if Time.now > deadline
          sleep 0.05
        end
      end

      def resume_after_socket_drop(steps, phone)
        before = phone.eval("performance.now()")
        dropped = steps.drop_link(phone).to_i
        @playtest.check("the harness dropped the relay link", "#{dropped} sockets closed") { dropped > 0 }
        drawn = wait_for_probe(phone, "world_drawn_at_ms", timeout: RESUME_TIMEOUT_SECONDS, after: before)
        @playtest.check("the world is drawn again after a dropped link") { drawn }
        dropped > 0 && drawn ? (drawn - before).round(1) : nil
      end

      def resume_after_reload(steps, phone)
        started_wall_ms = phone.eval("Date.now()")
        phone.reload
        steps.after_reload(phone)
        drawn = wait_for_probe(phone, "world_drawn_at_ms", timeout: RESUME_TIMEOUT_SECONDS)
        @playtest.check("the world is drawn again after a reload") { drawn }
        drawn ? (phone.eval("performance.timeOrigin") + drawn - started_wall_ms).round(1) : nil
      end
    end

    # Loads a game's steps file and answers the class it defined.
    def self.load_steps_class(path)
      before = PlaytestSteps.list_of_registered.dup
      load(path)
      added = PlaytestSteps.list_of_registered - before
      raise Refusal, "#{path} defines no subclass of AmberGameKit::Tooling::PlaytestSteps" if added.empty?
      added.last
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    steps_path = AmberGameKit::Tooling.take_option(arguments, "--steps") || Array(config["list_of_playtest_steps"]).first or
                 raise AmberGameKit::Tooling::Refusal, "give --steps FILE or list_of_playtest_steps in config/tooling.json"
    url = AmberGameKit::Tooling.take_option(arguments, "--url", config["url"]) or raise AmberGameKit::Tooling::Refusal, "give --url or url in config/tooling.json"
    minutes = AmberGameKit::Tooling.take_option(arguments, "--minutes", "1").to_f
    runner = AmberGameKit::Tooling.take_option(arguments, "--runner", "local")
    steps_class = AmberGameKit::Tooling.load_steps_class(File.expand_path(steps_path, game_root))
    run_name = AmberGameKit::Tooling.take_option(arguments, "--run", "#{File.basename(steps_path, ".rb")}-#{Time.now.utc.strftime("%Y%m%dT%H%M%SZ")}")
    is_serving = AmberGameKit::Tooling.take_flag?(arguments, "--serve")
    kit_commits = AmberGameKit::Tooling.kit_commits_for_receipt(game_root)
    playtest = AmberGameKit::Tooling::PlayGameOnReferencePhone.new(
      steps_class: steps_class, url: url, minutes: minutes, runner: runner,
      game: config["game"] || File.basename(game_root), kit_commit: kit_commits.fetch("kit_commit"),
      kit_commit_pinned: kit_commits.fetch("kit_commit_pinned"),
      run_path: File.join(game_root, "build", "playtest", "#{run_name}.json")
    )
    if is_serving
      FileUtils.mkdir_p(File.join(game_root, "build"))
      AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: game_root, serve_command: config["serve_command"], url: url).perform do |server|
        playtest.server = server
        playtest.perform
      end
    else
      playtest.perform
    end
    playtest.playtest.list_of_checks.each { |check| puts "#{check.passed? ? "PASS" : "FAIL"}  #{check.name}#{check.detail ? " (#{check.detail})" : ""}" }
    exit(playtest.playtest.passed? ? 0 : 1)
  end
end

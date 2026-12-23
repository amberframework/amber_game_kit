#!/usr/bin/ruby
# Long tap soak: one headless Chrome phone (390x844, temporary profile) plays a
# game against a running relay for --minutes minutes (3 or 60) with a steady
# stream of real input that the game's SoakBot supplies. The kit owns the
# minutes, the checks, memory, freeze detection and the report (Quest's run
# rules); Woodshop's co-op guest mode lets a second soak join as a guest.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/tap_soak.rb [--minutes 60] [--url URL] [--evidence DIR]
#     [--bot tooling/soak_bot.rb] [--role host|guest] [--code-file FILE] [--serve]
#
# Co-op: --code-file names a file the host writes its invite code to. With
# --role guest the soak instead waits for that file and joins with the code
# (bot.join_as_guest), then plays the same way with the same minute checks.
# Start the host and the guest at the same time.
#
# EVIDENCE/soak.jsonl: the first line names the run (host, git HEAD of the
# serving checkout, sha256 of the wasm the page loaded beside the one on
# disk), then one line per minute, then the summary. EVIDENCE/soak_minutes.json
# holds [{minute, responsive, wasm_memory_bytes}] for a run file.
# Each minute is a round of ROUND_SECONDS (60 s) of wall time, measured from
# the round's start: PLAY_SECONDS of play (the last WIND_DOWN_SECONDS start
# nothing long: bot.winding_down? is true), then the checks (the bot leaves
# any busy state, then check_move, check_panel_tap and check_rules_tap), then
# wind-down play until the round's 60 s are up. Rounds start on a fixed
# 60 s cadence, so --minutes 60 is 60 minutes of wall time; a round whose
# checks run past its 60 s ends when they finish and the next starts then.
# A minute passes when the three checks are ok, it has no console problem,
# page exception, eval error, play error or missed 15 s Chrome deadline, and
# its wall time is 55 to 90 s. A failed minute saves a screenshot (when the
# page still answers), the console log, the last 200 inputs and its line
# under EVIDENCE/freeze/, and the soak keeps going. A check that fails or
# stops on an error also saves a screenshot at that moment, when the page
# still answers (minute-NNN-move.png, -panel_tap.png, -rules_tap.png);
# minute-NNN.png is from the round's end.
#
# The run passes only when every minute passed, no message names a WebAssembly
# trap, the page loaded the wasm on disk, the bot's progress count rose in
# every stretch of stall_minutes (when the bot sets one), and linear memory
# held steady: its value at the last minute equals minute 30 (a run shorter
# than 60 minutes compares against its halfway minute and says so) and its
# peak is at most 64 MiB.
#
# AMBER_GAME_KIT_SOAK_CHECKOUT (a JSON file with "head" and "dirty") names the
# checkout when the serving folder is a copy with no git metadata (a
# cluster-pool job). AMBER_GAME_KIT_SOAK_HANG_AFTER_MINUTE=N proves the freeze
# handling: after minute N the page loops forever.
require_relative "kit_tooling"
require_relative "chrome_pipe"
require_relative "playtest"
require "fileutils"
require "socket"
require "time"

module AmberGameKit
  module Tooling
    module SoakRules
      MEMORY_PEAK_LIMIT_BYTES = 64 * 1024 * 1024
      MEMORY_STEADY_FROM_MINUTE = 30
      INPUT_MEMORY = 200
      CONSOLE_MEMORY = 2000
      COMMAND_DEADLINE_SECONDS = 15
      ROUND_SECONDS = 60
      PLAY_SECONDS = 52
      WIND_DOWN_SECONDS = 32
      LEAVE_BUSY_SECONDS = 25
      MINUTE_SECONDS_RANGE = (55..90).freeze
      TRAP_PATTERN = /unreachable|RuntimeError|memory access out of bounds|Duplicate large block|out of bounds|Maximum call stack|GC Warning|Out of Memory|WebAssembly/i.freeze
    end

    # A Chrome command that got no reply within the deadline.
    class CommandDeadlineMissed < StandardError; end

    # The soak's own view of the page: every console problem, page exception
    # and failed evaluation kept in order, and a deadline on every command.
    class SoakPhone < ChromePipe
      attr_reader :list_of_console_problems, :list_of_exceptions, :list_of_eval_errors, :list_of_missed_deadlines, :list_of_log_lines

      def initialize(**options)
        @list_of_console_problems = []
        @list_of_exceptions = []
        @list_of_eval_errors = []
        @list_of_missed_deadlines = []
        @list_of_log_lines = []
        @deadline = nil
        super
      end

      def command(method, params = {}, session = nil)
        @deadline = Time.now + SoakRules::COMMAND_DEADLINE_SECONDS
        super
      rescue CommandDeadlineMissed
        @list_of_missed_deadlines << "#{Time.now.utc.iso8601(3)} #{method}"
        raise
      ensure
        @deadline = nil
      end

      def eval(expression, await: true)
        super
      rescue RuntimeError => error
        @list_of_eval_errors << error.message[0, 500]
        raise
      end

      # Closes Chrome, and stops it outright when it does not exit within 5 s.
      def close
        command("Browser.close") rescue nil
        5.times do
          break if (Process.wait(@pid, Process::WNOHANG) rescue true)
          sleep 1
        end
        Process.kill("KILL", @pid) rescue nil
        Process.wait(@pid) rescue nil
        FileUtils.rm_rf(@profile_dir)
      end

      def answers?
        eval("1") == 1
      rescue StandardError
        false
      end

      private

      def read_message
        loop do
          if (index = @buffer.index("\0"))
            raw = @buffer.slice!(0, index + 1)
            return JSON.parse(raw.chomp("\0"))
          end
          seconds_left = @deadline ? @deadline - Time.now : nil
          is_out_of_time = seconds_left && (seconds_left <= 0 || !IO.select([@from_chrome], nil, nil, seconds_left))
          raise CommandDeadlineMissed, "no reply from Chrome within #{SoakRules::COMMAND_DEADLINE_SECONDS} s" if is_out_of_time
          @buffer << @from_chrome.readpartial(1 << 16)
        end
      end

      def remember_event(message)
        method = message["method"]
        if method == "Runtime.consoleAPICalled"
          params = message["params"]
          text = (params["args"] || []).map { |arg| arg["value"] || arg["description"] }.join(" ")
          keep_log_line("#{params["type"]}: #{text}")
          if %w[error warning assert].include?(params["type"]) || text.start_with?("[rules]")
            @list_of_console_problems << "#{params["type"]}: #{text}"[0, 500]
          end
        elsif method == "Runtime.exceptionThrown"
          details = message.dig("params", "exceptionDetails") || {}
          text = details.dig("exception", "description") || details["text"].to_s
          keep_log_line("EXCEPTION: #{text}")
          @list_of_exceptions << text[0, 500]
        elsif method == "Log.entryAdded"
          entry = message.dig("params", "entry") || {}
          keep_log_line("log #{entry["level"]}: #{entry["text"]}")
        end
      end

      def keep_log_line(line)
        @list_of_log_lines << "#{Time.now.utc.iso8601(3)} #{line}"
        @list_of_log_lines.shift while @list_of_log_lines.size > SoakRules::CONSOLE_MEMORY
      end
    end

    # A game's soak bot subclasses this: the play loop and the three minute
    # checks are the game's; everything else is the kit's.
    class SoakBot
      @list_of_registered = []
      class << self
        attr_reader :list_of_registered

        def inherited(subclass)
          super
          SoakBot.list_of_registered << subclass
        end
      end

      attr_reader :soak

      def initialize(soak)
        @soak = soak
      end

      def phone
        @soak.phone
      end

      # Starts a game as host and answers its invite code.
      def start_as_host
        raise NotImplementedError, "#{self.class} must define start_as_host"
      end

      # Joins the host's game with its invite code (co-op guest mode).
      def join_as_guest(_code)
        raise NotImplementedError, "#{self.class} has no guest mode"
      end

      # One short burst of play; soak.winding_down? says not to start anything long.
      def play_a_little
        raise NotImplementedError, "#{self.class} must define play_a_little"
      end

      # Gets out of anything that would block the checks (a battle, a panel).
      def leave_busy_state(_seconds)
        true
      end

      # Each answers { "ok" => true/false, ... } with a "reason" when not ok.
      def check_move
        raise NotImplementedError, "#{self.class} must define check_move"
      end

      def check_panel_tap
        raise NotImplementedError, "#{self.class} must define check_panel_tap"
      end

      def check_rules_tap
        raise NotImplementedError, "#{self.class} must define check_rules_tap"
      end

      # A count that rises as play makes progress (battles, crafts); nil turns the stall rule off.
      def progress_count
        nil
      end

      # Minutes in a row without progress that fail the run (nil: no stall rule).
      def stall_minutes
        nil
      end

      # The rules module's linear memory in bytes.
      def wasm_memory_bytes
        phone.eval("(() => { const report = window.amberGameKitProbe && window.amberGameKitProbe.report(); return report ? report.wasm_memory_bytes : null; })()")
      end
    end

    # Judges a finished soak from its minute records (no Chrome).
    class JudgeSoakRun
      attr_reader :summary

      def initialize(list_of_records:, planned_minutes:, identity:, list_of_messages:, stall_minutes: nil)
        @list_of_records = list_of_records
        @planned_minutes = planned_minutes
        @identity = identity
        @list_of_messages = list_of_messages
        @stall_minutes = stall_minutes
      end

      def perform
        records = @list_of_records
        steady_from_minute = @planned_minutes >= 60 ? SoakRules::MEMORY_STEADY_FROM_MINUTE : [(@planned_minutes + 1) / 2, 1].max
        steady_record = records.find { |record| record["minute"] == steady_from_minute } || records.first || {}
        last_record = records.last || {}
        list_of_memory_bytes = records.map { |record| record["wasm_linear_memory_bytes"] }
        peak = list_of_memory_bytes.compact.max
        is_memory_steady = records.any? && !list_of_memory_bytes.include?(nil) &&
                           last_record["wasm_linear_memory_bytes"] == steady_record["wasm_linear_memory_bytes"] &&
                           peak.to_i <= SoakRules::MEMORY_PEAK_LIMIT_BYTES
        list_of_failed_minutes = records.reject { |record| record["passed"] }.map { |record| record["minute"] }
        list_of_traps = @list_of_messages.select { |message| message =~ SoakRules::TRAP_PATTERN }
        list_of_stalled_from = []
        if @stall_minutes
          records.each_cons(@stall_minutes) do |window|
            list_of_stalled_from << window.first["minute"] if window.all? { |record| record["progress_this_minute"].to_i.zero? }
          end
        end
        is_wasm_on_disk = !@identity.nil? && !@identity["wasm_loaded_sha256"].nil? && @identity["wasm_loaded_sha256"] == @identity["wasm_on_disk_sha256"]
        passed = records.size >= @planned_minutes && list_of_failed_minutes.empty? && list_of_traps.empty? && is_memory_steady &&
                 list_of_stalled_from.empty? && is_wasm_on_disk
        # A run that played no minute reads as the failure it is: no minute
        # passed and no progress came (issue #3).
        @summary = {
          "summary" => true, "passed" => passed, "minutes" => records.size, "planned_minutes" => @planned_minutes,
          "every_minute_passed" => records.any? && list_of_failed_minutes.empty?, "failed_minutes" => list_of_failed_minutes,
          "wasm_traps" => list_of_traps.first(5),
          "memory_steady_from_minute" => steady_record["minute"],
          "memory_steady_from_note" => steady_record["minute"] == SoakRules::MEMORY_STEADY_FROM_MINUTE ? "minute 30" : "the run has no minute 30, so it compares against minute #{steady_record["minute"]}",
          "memory_bytes_at_steady_from_minute" => steady_record["wasm_linear_memory_bytes"], "memory_bytes_at_end" => last_record["wasm_linear_memory_bytes"],
          "memory_peak_bytes" => peak, "memory_peak_limit_bytes" => SoakRules::MEMORY_PEAK_LIMIT_BYTES, "memory_steady" => is_memory_steady,
          "stalled_from_minutes" => list_of_stalled_from.first(5), "progress_kept_coming" => records.any? && list_of_stalled_from.empty?,
          "wasm_loaded_is_on_disk" => is_wasm_on_disk,
          "git_head" => @identity && @identity["git_head"], "wasm_loaded_sha256" => @identity && @identity["wasm_loaded_sha256"],
          "utc" => Time.now.utc.iso8601,
        }
        self
      end

      def passed?
        @summary["passed"]
      end

      # The run file's soak_minutes: [{minute, responsive, wasm_memory_bytes}].
      def list_of_soak_minutes
        @list_of_records.map { |record| { "minute" => record["minute"], "responsive" => record["passed"] == true, "wasm_memory_bytes" => record["wasm_linear_memory_bytes"] } }
      end
    end

    # The soak itself.
    class SoakGameByTapping
      include SoakRules

      attr_reader :phone, :judge

      def initialize(bot_class:, url:, evidence_dir:, minutes:, game_root:, wasm_path:, role: "host", code_file: nil, phone_factory: nil, clock: nil)
        @bot_class = bot_class
        @url = url
        @evidence_dir = evidence_dir
        @minutes = minutes
        @game_root = game_root
        @wasm_path = wasm_path
        @role = role
        @code_file = code_file
        # The round clock; specs give a fake one so a round takes no real time.
        @clock = clock || -> { Time.now }
        @phone_factory = phone_factory || -> { SoakPhone.new(label: @role == "guest" ? "soak-guest" : "soak") }
        @list_of_inputs = []
        @input_count = 0
        @inputs_seen = 0
        @seen_count_by_list = Hash.new(0)
        @list_of_play_errors = []
        @wind_down_at = @clock.call
        @progress_at_last_line = 0
      end

      def note_input(kind, detail = "")
        @input_count += 1
        @list_of_inputs << "#{Time.now.utc.iso8601(3)} #{kind} #{detail}".strip
        @list_of_inputs.shift while @list_of_inputs.size > INPUT_MEMORY
      end

      def winding_down?
        @clock.call >= @wind_down_at
      end

      def perform
        FileUtils.mkdir_p([File.join(@evidence_dir, "freeze"), File.join(@evidence_dir, "screens")])
        jsonl = File.join(@evidence_dir, "soak.jsonl")
        File.write(jsonl, "")
        list_of_records = []
        identity = nil
        begin
          @phone = @phone_factory.call
          @phone.page("Log.enable")
          @phone.navigate(@url)
          bot = @bot_class.new(self)
          identity = run_identity
          append(jsonl, identity)
          begin_play(bot)
          @phone.screenshot(File.join(@evidence_dir, "screens", "minute-000.png")) rescue nil
          minute = 0
          minute_started_at = @clock.call
          while minute < @minutes
            play_until = minute_started_at + PLAY_SECONDS
            @wind_down_at = play_until - WIND_DOWN_SECONDS
            play_until_time(bot, play_until)
            minute += 1
            checks = run_checks(bot, minute)
            round_ends_at = minute_started_at + ROUND_SECONDS
            play_until_time(bot, round_ends_at)
            record = record_round(minute, minute_started_at, checks)
            append(jsonl, record)
            list_of_records << record
            minute_started_at = [round_ends_at, @clock.call].max
            if ENV["AMBER_GAME_KIT_SOAK_HANG_AFTER_MINUTE"].to_i == minute
              @phone.eval("setTimeout(() => { for (;;) {} }, 0); true")
              note_input("hang", "the page was told to loop forever (AMBER_GAME_KIT_SOAK_HANG_AFTER_MINUTE)")
            end
            @phone.screenshot(File.join(@evidence_dir, "screens", format("minute-%03d.png", minute))) rescue nil if (minute % 10).zero?
          end
        ensure
          list_of_messages = @phone ? @phone.list_of_console_problems + @phone.list_of_exceptions + @phone.list_of_eval_errors : []
          @judge = JudgeSoakRun.new(list_of_records: list_of_records, planned_minutes: @minutes, identity: identity,
                                    list_of_messages: list_of_messages, stall_minutes: (bot.stall_minutes rescue nil)).perform
          append(jsonl, @judge.summary)
          File.write(File.join(@evidence_dir, "soak_minutes.json"), JSON.pretty_generate(@judge.list_of_soak_minutes) + "\n")
          File.write(File.join(@evidence_dir, "console.log"), @phone.list_of_log_lines.join("\n") + "\n") if @phone
          File.write(File.join(@evidence_dir, "last_inputs.log"), @list_of_inputs.join("\n") + "\n")
          @phone.close if @phone
        end
        self
      end

      private

      # Plays in short bursts until *time*; a burst that raises is noted and play goes on.
      def play_until_time(bot, time)
        while @clock.call < time
          begin
            bot.play_a_little
          rescue StandardError => error
            @list_of_play_errors << "play: #{error.class}: #{error.message[0, 300]}"
            note_input("error", "#{error.class}: #{error.message[0, 200]}")
            sleep 1
          end
        end
      end

      def append(path, record)
        File.open(path, "a") { |file| file.puts(JSON.generate(record)) }
        puts JSON.generate(record)
      end

      def begin_play(bot)
        if @role == "guest"
          raise Refusal, "--role guest needs --code-file" unless @code_file
          deadline = Time.now + 120
          sleep 0.5 until (File.exist?(@code_file) && !File.read(@code_file).strip.empty?) || Time.now > deadline
          code = File.exist?(@code_file) ? File.read(@code_file).strip : ""
          raise Refusal, "no invite code appeared in #{@code_file} within 120 s" if code.empty?
          bot.join_as_guest(code)
          puts "joined #{code} as a guest, playing #{@minutes} minutes"
        else
          code = bot.start_as_host
          File.write(@code_file, "#{code}\n") if @code_file
          puts "hosting #{code}, playing #{@minutes} minutes"
        end
      end

      def failed_check(reason)
        { "ok" => false, "reason" => reason }
      end

      def new_entries(list, name)
        seen = @seen_count_by_list[name]
        @seen_count_by_list[name] = list.size
        list[seen..-1] || []
      end

      def summary_of(list_of_messages)
        { "count" => list_of_messages.size, "first" => list_of_messages.first(3) }
      end

      # The minute's checks: leave any busy state, then move, panel tap and
      # rules tap, then read memory and progress.
      def run_checks(bot, minute)
        move = panel_tap = rules_tap = memory_bytes = progress = nil
        if @phone.answers?
          begin
            bot.leave_busy_state(LEAVE_BUSY_SECONDS)
            move = keep_failed_check_screenshot(minute, "move", bot.check_move)
            panel_tap = keep_failed_check_screenshot(minute, "panel_tap", bot.check_panel_tap)
            rules_tap = keep_failed_check_screenshot(minute, "rules_tap", bot.check_rules_tap)
            memory_bytes = bot.wasm_memory_bytes
            progress = bot.progress_count
          rescue StandardError => error
            @list_of_play_errors << "check: #{error.class}: #{error.message[0, 300]}"
            reason = "check stopped: #{error.message[0, 200]}"
            # The check that stopped keeps the screenshot; the ones after it never ran.
            if move.nil?
              move = keep_failed_check_screenshot(minute, "move", failed_check(reason))
            elsif panel_tap.nil?
              panel_tap = keep_failed_check_screenshot(minute, "panel_tap", failed_check(reason))
            elsif rules_tap.nil?
              rules_tap = keep_failed_check_screenshot(minute, "rules_tap", failed_check(reason))
            end
            panel_tap ||= failed_check(reason)
            rules_tap ||= failed_check(reason)
          end
        else
          reason = "the page did not answer a one-line evaluation within #{COMMAND_DEADLINE_SECONDS} s"
          move = panel_tap = rules_tap = failed_check(reason)
        end
        { move: move, panel_tap: panel_tap, rules_tap: rules_tap, memory_bytes: memory_bytes, progress: progress }
      end

      # A failed check's screenshot, taken before play goes on; answers the check.
      def keep_failed_check_screenshot(minute, name, check)
        return check if check["ok"]
        file_name = format("minute-%03d-%s.png", minute, name)
        @phone.screenshot(File.join(@evidence_dir, "freeze", file_name))
        check.merge("screenshot" => File.join("freeze", file_name))
      rescue StandardError => error
        check.merge("screenshot_error" => error.message[0, 200])
      end

      # The minute's line, once its round of wall time is over: the checks,
      # everything the page and the play said during the round, and its span.
      def record_round(minute, minute_started_at, checks)
        move, panel_tap, rules_tap = checks[:move], checks[:panel_tap], checks[:rules_tap]
        memory_bytes, progress = checks[:memory_bytes], checks[:progress]
        console_problems = new_entries(@phone.list_of_console_problems, :console)
        exceptions = new_entries(@phone.list_of_exceptions, :exceptions)
        eval_errors = new_entries(@phone.list_of_eval_errors, :evals)
        missed_deadlines = new_entries(@phone.list_of_missed_deadlines, :deadlines)
        play_errors = new_entries(@list_of_play_errors, :play)
        progress_this_minute = progress.nil? ? nil : progress - @progress_at_last_line
        @progress_at_last_line = progress unless progress.nil?
        minute_ended_at = @clock.call
        minute_seconds = (minute_ended_at - minute_started_at).round(1)
        is_minute_length_ok = MINUTE_SECONDS_RANGE.cover?(minute_seconds)
        is_tap_answered = panel_tap["ok"] && rules_tap["ok"]
        record = {
          "minute" => minute, "role" => @role, "utc" => minute_ended_at.utc.iso8601, "started_utc" => minute_started_at.utc.iso8601,
          "seconds" => minute_seconds, "minute_length_ok" => is_minute_length_ok,
          "character_moved" => move["ok"], "move" => move, "tap_answered" => is_tap_answered, "panel_tap" => panel_tap, "rules_tap" => rules_tap,
          "wasm_linear_memory_bytes" => memory_bytes,
          "console_problems" => summary_of(console_problems), "page_exceptions" => summary_of(exceptions),
          "eval_errors" => summary_of(eval_errors), "play_errors" => summary_of(play_errors),
          "frozen" => missed_deadlines.any?, "missed_deadlines" => missed_deadlines.first(3),
          "inputs" => @input_count - @inputs_seen, "progress_this_minute" => progress_this_minute,
        }
        record["passed"] = move["ok"] && is_tap_answered && console_problems.empty? && exceptions.empty? && eval_errors.empty? &&
                           play_errors.empty? && missed_deadlines.empty? && is_minute_length_ok ? true : false
        @inputs_seen = @input_count
        save_freeze(minute, record) unless record["passed"]
        record
      end

      def save_freeze(minute, record)
        stamp = format("minute-%03d", minute)
        freeze_dir = File.join(@evidence_dir, "freeze")
        if @phone.answers?
          begin
            @phone.screenshot(File.join(freeze_dir, "#{stamp}.png"))
          rescue StandardError => error
            record["freeze_screenshot_error"] = error.message
          end
        else
          record["freeze_screenshot_error"] = "the page did not answer, so no screenshot"
        end
        File.write(File.join(freeze_dir, "#{stamp}-console.log"), @phone.list_of_log_lines.join("\n") + "\n")
        File.write(File.join(freeze_dir, "#{stamp}-inputs.log"), @list_of_inputs.join("\n") + "\n")
        File.write(File.join(freeze_dir, "#{stamp}-line.json"), JSON.pretty_generate(record))
      end

      # The first line: which checkout served the page and which wasm it loaded.
      def run_identity
        head = Tooling.git_head(@game_root)
        if head
          checkout = { "head" => head, "dirty" => Tooling.git_dirty?(@game_root), "source" => "git in #{@game_root}" }
        elsif (path = ENV["AMBER_GAME_KIT_SOAK_CHECKOUT"]) && File.exist?(path)
          checkout = JSON.parse(File.read(path)).merge("source" => "#{path}, written before the folder was copied")
        else
          checkout = { "head" => nil, "dirty" => nil, "source" => "no git metadata and no AMBER_GAME_KIT_SOAK_CHECKOUT" }
        end
        relative_wasm = @wasm_path.sub(%r{\A#{Regexp.escape(File.join(@game_root, "web"))}/}, "")
        loaded = @phone.eval(<<~JS.strip) rescue [nil, nil, nil]
          (async () => {
            const response = await fetch(new URL(#{relative_wasm.to_json}, document.baseURI), { cache: "force-cache" });
            const bytes = await response.arrayBuffer();
            const digest = await crypto.subtle.digest("SHA-256", bytes);
            return [response.url, bytes.byteLength, Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("")];
          })()
        JS
        {
          "run" => true, "role" => @role, "host" => Socket.gethostname, "utc" => Time.now.utc.iso8601, "page" => @url,
          "git_head" => checkout["head"], "checkout_dirty" => checkout["dirty"], "checkout_source" => checkout["source"],
          "wasm_url" => loaded[0], "wasm_loaded_bytes" => loaded[1], "wasm_loaded_sha256" => loaded[2],
          "wasm_on_disk_sha256" => File.exist?(@wasm_path) ? Digest::SHA256.file(@wasm_path).hexdigest : nil,
          "planned_minutes" => @minutes, "command_deadline_seconds" => COMMAND_DEADLINE_SECONDS,
        }
      end
    end

    def self.load_soak_bot_class(path)
      before = SoakBot.list_of_registered.dup
      load(path)
      added = SoakBot.list_of_registered - before
      raise Refusal, "#{path} defines no subclass of AmberGameKit::Tooling::SoakBot" if added.empty?
      added.last
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    $stdout.sync = true
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    bot_path = AmberGameKit::Tooling.take_option(arguments, "--bot", config["soak_bot"]) or raise AmberGameKit::Tooling::Refusal, "give --bot FILE or soak_bot in config/tooling.json"
    url = AmberGameKit::Tooling.take_option(arguments, "--url", config["url"]) or raise AmberGameKit::Tooling::Refusal, "give --url or url in config/tooling.json"
    minutes = AmberGameKit::Tooling.take_option(arguments, "--minutes", "60").to_i
    role = AmberGameKit::Tooling.take_option(arguments, "--role", "host")
    raise AmberGameKit::Tooling::Refusal, "--role takes host or guest" unless %w[host guest].include?(role)
    code_file = AmberGameKit::Tooling.take_option(arguments, "--code-file")
    evidence = File.expand_path(AmberGameKit::Tooling.take_option(arguments, "--evidence", File.join("build", "soak", "#{role}-#{minutes}m")), game_root)
    wasm_path = File.join(game_root, config["wasm"] || "web/wasm/#{config["game"] || File.basename(game_root)}.wasm")
    soak = AmberGameKit::Tooling::SoakGameByTapping.new(
      bot_class: AmberGameKit::Tooling.load_soak_bot_class(File.expand_path(bot_path, game_root)), url: url, evidence_dir: evidence,
      minutes: minutes, game_root: game_root, wasm_path: wasm_path, role: role, code_file: code_file && File.expand_path(code_file, game_root)
    )
    if AmberGameKit::Tooling.take_flag?(arguments, "--serve")
      FileUtils.mkdir_p(File.join(game_root, "build"))
      AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: game_root, serve_command: config["serve_command"], url: url).perform { |_server| soak.perform }
    else
      soak.perform
    end
    exit(soak.judge.passed? ? 0 : 1)
  end
end

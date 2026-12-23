require_relative "spec_helper"
require_relative "../tap_soak"

describe "tap_soak judgment" do
  def records(count, memory_at: ->(_minute) { 20_000_000 }, failed: [])
    (1..count).map do |minute|
      { "minute" => minute, "passed" => !failed.include?(minute), "wasm_linear_memory_bytes" => memory_at.call(minute), "progress_this_minute" => 1 }
    end
  end

  def judge(list, planned: 60, identity: { "wasm_loaded_sha256" => "a", "wasm_on_disk_sha256" => "a" }, messages: [], stall: nil)
    AmberGameKit::Tooling::JudgeSoakRun.new(list_of_records: list, planned_minutes: planned, identity: identity,
                                            list_of_messages: messages, stall_minutes: stall).perform
  end

  it "passes a steady 60-minute run and compares against minute 30" do
    result = judge(records(60, memory_at: ->(minute) { minute < 4 ? 16_000_000 : 25_600_000 }))
    assert result.passed?
    assert_equal 30, result.summary["memory_steady_from_minute"]
    assert_equal 60, result.list_of_soak_minutes.size
    assert_equal({ "minute" => 1, "responsive" => true, "wasm_memory_bytes" => 16_000_000 }, result.list_of_soak_minutes.first)
  end

  it "fails memory that grew after minute 30 or peaked over 64 MiB" do
    refute judge(records(60, memory_at: ->(minute) { minute > 45 ? 30_000_000 : 25_000_000 })).passed?
    refute judge(records(60, memory_at: ->(_minute) { 70_000_000 })).passed?
  end

  it "compares a 3-minute run against its halfway minute and says so" do
    result = judge(records(3), planned: 3)
    assert result.passed?
    assert_equal 2, result.summary["memory_steady_from_minute"]
    assert_match(/no minute 30/, result.summary["memory_steady_from_note"])
  end

  it "fails a failed minute, a trap, a wasm that is not the one on disk, a short run and a stall" do
    refute judge(records(3, failed: [2]), planned: 3).passed?
    refute judge(records(3), planned: 3, messages: ["error: RuntimeError: unreachable"]).passed?
    refute judge(records(3), planned: 3, identity: { "wasm_loaded_sha256" => "a", "wasm_on_disk_sha256" => "b" }).passed?
    refute judge(records(2), planned: 3).passed?
    stalled = records(12).each { |record| record["progress_this_minute"] = 0 }
    refute judge(stalled, planned: 12, stall: 10).passed?
    assert judge(stalled, planned: 12).passed?, "no stall rule without stall_minutes"
  end

  it "reports a run that played no minute as no minute passed and no progress (issue #3)" do
    result = judge([], planned: 1, stall: 10)
    refute result.passed?
    assert_equal 0, result.summary["minutes"]
    assert_equal false, result.summary["every_minute_passed"]
    assert_equal false, result.summary["progress_kept_coming"]
  end
end

# Review 3 (R3-m2): a soak minute is a round of 60 s of wall time, play plus
# checks, so --minutes 60 is 60 minutes; a round outside 55 to 90 s fails.
describe "tap_soak rounds" do
  include ToolingSpecHelper

  # A clock that moves only when the fake bot plays or checks.
  class FakeSoakClock
    attr_reader :now

    def initialize
      @now = Time.utc(2026, 11, 30, 12, 0, 0)
    end

    def advance(seconds)
      @now += seconds
    end
  end

  # Just enough of SoakPhone for a run: every evaluation answers, nothing is logged.
  class FakeSoakPhone
    attr_reader :list_of_console_problems, :list_of_exceptions, :list_of_eval_errors, :list_of_missed_deadlines, :list_of_log_lines

    def initialize(wasm_sha256, take_screenshot)
      @wasm_sha256 = wasm_sha256
      @take_screenshot = take_screenshot
      @list_of_console_problems = []
      @list_of_exceptions = []
      @list_of_eval_errors = []
      @list_of_missed_deadlines = []
      @list_of_log_lines = []
    end

    def page(*_arguments); end

    def navigate(_url); end

    def screenshot(path)
      @take_screenshot.call(path)
    end

    def close; end

    def answers?
      true
    end

    def eval(_expression, await: true)
      ["http://127.0.0.1/sample.wasm", 4, @wasm_sha256]
    end
  end

  # Plays one second per burst; the checks take check_seconds.
  class FakeSoakBot
    class << self
      attr_accessor :clock, :check_seconds
    end

    def initialize(_soak); end

    def start_as_host
      "BCDF"
    end

    def play_a_little
      self.class.clock.advance(1)
    end

    def leave_busy_state(_seconds)
      self.class.clock.advance(self.class.check_seconds)
    end

    def check_move
      { "ok" => true }
    end

    def check_panel_tap
      { "ok" => true }
    end

    def check_rules_tap
      { "ok" => true }
    end

    def wasm_memory_bytes
      1_000_000
    end

    def progress_count
      nil
    end

    def stall_minutes
      nil
    end
  end

  # list_of_screenshots gets each screenshot's path and the seconds since the
  # start; nil makes every screenshot fail.
  def soak_with_checks_of(check_seconds, minutes: 3, bot_class: FakeSoakBot, list_of_screenshots: [])
    clock = FakeSoakClock.new
    bot_class.clock = clock
    bot_class.check_seconds = check_seconds
    Dir.mktmpdir do |dir|
      wasm_path = write_file(File.join(dir, "web", "wasm", "sample.wasm"), "wasm")
      wasm_sha256 = Digest::SHA256.file(wasm_path).hexdigest
      started_at = clock.now
      take_screenshot = lambda do |path|
        raise "no screenshot" unless list_of_screenshots
        list_of_screenshots << [path, (clock.now - started_at).round]
      end
      soak = AmberGameKit::Tooling::SoakGameByTapping.new(
        bot_class: bot_class, url: "http://127.0.0.1/", evidence_dir: File.join(dir, "evidence"), minutes: minutes,
        game_root: dir, wasm_path: wasm_path, phone_factory: -> { FakeSoakPhone.new(wasm_sha256, take_screenshot) }, clock: -> { clock.now }
      )
      out, = capture_io { soak.perform }
      list_of_records = out.lines.map { |line| JSON.parse(line) rescue nil }.compact.select { |line| line.key?("minute") }
      [soak, list_of_records, clock.now - started_at]
    end
  end

  it "makes each round 60 s of wall time, play plus checks, so 3 minutes take 180 s" do
    soak, list_of_records, elapsed = soak_with_checks_of(2)
    assert_equal [60.0, 60.0, 60.0], list_of_records.map { |record| record["seconds"] }
    assert list_of_records.all? { |record| record["minute_length_ok"] && record["passed"] }
    assert_equal 180, elapsed
    assert soak.judge.passed?
  end

  it "fails a round whose checks run it past 90 s of wall time" do
    soak, list_of_records, _elapsed = soak_with_checks_of(40, minutes: 1)
    assert_equal 92.0, list_of_records.first["seconds"]
    refute list_of_records.first["minute_length_ok"]
    refute soak.judge.passed?
  end

  # Its walker is stuck; the phone notes what was on screen at each screenshot.
  class StuckWalkerSoakBot < FakeSoakBot
    def check_move
      { "ok" => false, "reason" => "stuck" }
    end
  end

  it "takes a failed check's screenshot at once, before the rest of the round's play" do
    list_of_screenshots = []
    _soak, list_of_records, = soak_with_checks_of(2, minutes: 1, bot_class: StuckWalkerSoakBot, list_of_screenshots: list_of_screenshots)
    assert_equal "freeze/minute-001-move.png", list_of_records.first["move"]["screenshot"]
    refute list_of_records.first["passed"]
    taken_after = list_of_screenshots.select { |path, _| path.include?("/freeze/") }.map { |path, at| [File.basename(path), at] }
    assert_equal [["minute-001-move.png", 54], ["minute-001.png", 60]], taken_after
  end

  # Its panel check stops on an error.
  class StoppedPanelSoakBot < FakeSoakBot
    def check_panel_tap
      raise "no panel"
    end
  end

  it "takes the screenshot of a check that stops on an error, and only of that check" do
    list_of_screenshots = []
    _soak, list_of_records, = soak_with_checks_of(2, minutes: 1, bot_class: StoppedPanelSoakBot, list_of_screenshots: list_of_screenshots)
    record = list_of_records.first
    assert_equal({ "ok" => true }, record["move"])
    assert_equal({ "ok" => false, "reason" => "check stopped: no panel", "screenshot" => "freeze/minute-001-panel_tap.png" }, record["panel_tap"])
    assert_equal({ "ok" => false, "reason" => "check stopped: no panel" }, record["rules_tap"])
    assert_equal %w[minute-001-panel_tap.png minute-001.png], list_of_screenshots.map { |path, _| File.basename(path) if path.include?("/freeze/") }.compact
  end

  it "keeps a failed check whose screenshot fails, and says so" do
    _soak, list_of_records, = soak_with_checks_of(2, minutes: 1, bot_class: StuckWalkerSoakBot, list_of_screenshots: nil)
    assert_equal({ "ok" => false, "reason" => "stuck", "screenshot_error" => "no screenshot" }, list_of_records.first["move"])
  end

  it "takes 55 to 90 s as the passing span of a round" do
    assert_equal (55..90), AmberGameKit::Tooling::SoakRules::MINUTE_SECONDS_RANGE
  end
end

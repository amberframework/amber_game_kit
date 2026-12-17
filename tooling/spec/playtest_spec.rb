require_relative "spec_helper"
require_relative "../playtest"
require_relative "../budget_check"

# A phone that answers the runner's evaluations the way a page with the
# performance probe would, without Chrome.
class FakeProbePhone
  PROBE = {
    "kit_probe_version" => 1, "frame_work_ms" => [4.0, 5.0], "frame_interval_ms" => [16.7, 16.7],
    "long_animation_frame_count" => 0, "long_animation_frame_over_budget_count" => 0,
    "list_of_response_samples" => [{ "action_kind" => "button", "device" => "touch", "response_ms" => 30.0 }],
    "first_playable_at_ms" => 500.0, "world_drawn_at_ms" => 500.0, "wasm_memory_bytes" => 1, "wasm_memory_peak_bytes" => 2,
  }.freeze

  attr_reader :console_lines, :list_of_seconds_played

  def initialize(sockets_to_drop: 1)
    @console_lines = []
    @time_origin = 1_000_000.0
    @world_drawn_at_ms = 500.0
    @sockets_to_drop = sockets_to_drop
    @list_of_seconds_played = []
  end

  def navigate(_url); end

  def eval(expression)
    case expression
    when "Boolean(window.amberGameKitProbe)" then true
    when /report\.first_playable_at_ms/ then 500.0
    when /report\.world_drawn_at_ms/ then @world_drawn_at_ms
    when "performance.timeOrigin" then @time_origin
    when "performance.now()" then 10_000.0
    when "Date.now()" then 1_020_000.0
    when AmberGameKit::Tooling::PROBE_REPORT_SCRIPT then PROBE.dup
    else raise "unexpected eval #{expression}"
    end
  end

  def transferred_bytes_before(wall_seconds)
    wall_seconds == (1_000_000.0 + 500.0) / 1000.0 ? 1_234_567 : -1
  end

  def drop_sockets
    @world_drawn_at_ms = 10_420.0 if @sockets_to_drop > 0
    @sockets_to_drop
  end

  def reload
    @time_origin = 1_020_100.0
    @world_drawn_at_ms = 800.0
  end

  def close; end
end

class SampleSpecSteps < AmberGameKit::Tooling::PlaytestSteps
  def list_of_declared_action_kinds
    %w[button]
  end

  def play(phone, seconds)
    phone.list_of_seconds_played << seconds
    playtest.check("the sample steps ran") { true }
  end
end

# Records when the runner takes the probe report, reloads and hands over to
# after_measurement.
class OrderRecordingPhone < FakeProbePhone
  attr_reader :list_of_events

  def initialize
    super
    @list_of_events = []
  end

  def eval(expression)
    @list_of_events << "probe report" if expression == AmberGameKit::Tooling::PROBE_REPORT_SCRIPT
    super
  end

  def reload
    @list_of_events << "reload"
    super
  end
end

class AfterMeasurementSpecSteps < SampleSpecSteps
  def start(phone)
    phone.list_of_events << "start"
  end

  def after_measurement(phone)
    phone.list_of_events << "after_measurement"
  end
end

describe "playtest" do
  include ToolingSpecHelper

  before { @dir = Dir.mktmpdir }
  after { FileUtils.rm_rf(@dir) }

  def play_sample(phone)
    path = File.join(@dir, "build", "playtest", "sample.json")
    AmberGameKit::Tooling::PlayGameOnReferencePhone.new(
      steps_class: SampleSpecSteps, url: "http://127.0.0.1:1/game/", minutes: 0.5, runner: "local",
      game: "sample_game", kit_commit: "c" * 40, kit_commit_pinned: "d" * 40, run_path: path, phone_factory: ->(_label, _options) { phone }, output: StringIO.new
    ).perform
    JSON.parse(File.read(path))
  end

  it "writes the run file in the contract shape" do
    phone = FakeProbePhone.new
    run_file = play_sample(phone)
    assert_equal %w[declared_action_kinds game kit_commit kit_commit_pinned list_of_checks minutes probe resume_ms resume_ms_by_cause runner
                    transferred_bytes_before_first_playable utc], run_file.keys.sort
    assert_equal "sample_game", run_file["game"]
    assert_equal "c" * 40, run_file["kit_commit"], "the kit the tool ran from"
    assert_equal "d" * 40, run_file["kit_commit_pinned"], "the game's pin, beside it"
    assert_equal "local", run_file["runner"]
    assert_equal AmberGameKit::Tooling::LIST_OF_PROBE_KEYS.sort, run_file["probe"].keys.sort
    assert_equal 1_234_567, run_file["transferred_bytes_before_first_playable"]
    assert_equal({ "after_socket_drop" => 420.0, "after_reload" => 900.0 }, run_file["resume_ms_by_cause"])
    assert_equal 900.0, run_file["resume_ms"]
    assert_equal %w[button], run_file["declared_action_kinds"]
    assert_equal [30], phone.list_of_seconds_played
    assert run_file["list_of_checks"].all? { |check| check["passed"] }, run_file["list_of_checks"].inspect
  end

  # Review 3 performance check: the extra rooms' phones once opened inside
  # the measured stretch and cost the reference runner its dropped-frame budget.
  it "runs after_measurement only after the probe report and both resume timings" do
    phone = OrderRecordingPhone.new
    path = File.join(@dir, "build", "playtest", "order.json")
    AmberGameKit::Tooling::PlayGameOnReferencePhone.new(
      steps_class: AfterMeasurementSpecSteps, url: "http://127.0.0.1:1/game/", minutes: 0.5, runner: "local",
      game: "sample_game", kit_commit: "c" * 40, run_path: path, phone_factory: ->(_label, _options) { phone }, output: StringIO.new
    ).perform
    assert_equal ["start", "probe report", "reload", "after_measurement"], phone.list_of_events
  end

  it "leaves resume unmeasured and fails a check when no socket could be dropped" do
    run_file = play_sample(FakeProbePhone.new(sockets_to_drop: 0))
    assert_nil run_file["resume_ms"]
    failed = run_file["list_of_checks"].reject { |check| check["passed"] }.map { |check| check["name"] }
    assert_includes failed, "the harness dropped the relay link"
  end

  it "produces a run file budget_check.rb reads" do
    run_file = play_sample(FakeProbePhone.new)
    budget = AmberGameKit::Tooling::BudgetForRun.new(default_budget: JSON.parse(File.read(File.join(kit_root, "tooling", "budgets", "default.json")))).perform
    check = AmberGameKit::Tooling::CheckRunAgainstBudget.new(run: run_file, budget: budget).perform
    assert_equal ["input_response_samples[button]"], check.list_of_missed_lines.map(&:measure)
  end

  it "refuses a probe report missing contract keys" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) do
      AmberGameKit::Tooling::PlaytestRunFile.new(game: "g", kit_commit: "c", runner: "local", probe: { "frame_work_ms" => [] },
                                                 transferred_bytes_before_first_playable: 1, resume_ms_by_cause: {},
                                                 declared_action_kinds: [], list_of_checks: [], minutes: 1).perform
    end
    assert_match(/lacks kit_probe_version/, error.message)
  end

  # The reload check that missed in CI said only "not true within 15 s"; a
  # missed check now records what the page showed.
  it "records the detail of a missed eventually check, once, and none on a pass" do
    playtest = AmberGameKit::Tooling::Playtest.new(url: "http://127.0.0.1:1/game/", phone_factory: ->(_label, _options) { nil })
    calls = 0
    assert_equal false, playtest.eventually("never true", timeout: 0.05, interval: 0.01, detail: -> { calls += 1; "use count 148" }) { false }
    assert_equal true, playtest.eventually("true at once", timeout: 0.05, detail: -> { calls += 1; "unused" }) { true }
    missed, passed = playtest.list_of_checks
    assert_equal "not true within 0.05 s; use count 148", missed.detail
    assert_nil passed.detail
    assert_equal 1, calls
    playtest.eventually("detail raises", timeout: 0.01, detail: -> { raise "page gone" }) { false }
    assert_equal "not true within 0.01 s; RuntimeError: page gone", playtest.list_of_checks.last.detail
  end

  it "loads a steps file and finds its class" do
    path = write_file(File.join(@dir, "steps.rb"), "class LoadedSpecSteps < AmberGameKit::Tooling::PlaytestSteps\n  def play(_phone, _seconds); end\nend\n")
    assert_equal "LoadedSpecSteps", AmberGameKit::Tooling.load_steps_class(path).name
    empty = write_file(File.join(@dir, "empty.rb"), "# nothing\n")
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling.load_steps_class(empty) }
  end
end

# Review 4 (R4-2): the relay-restart step restarts the served game.
describe AmberGameKit::Tooling::ServeGameWhileRunning do
  include ToolingSpecHelper

  before do
    @dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@dir, "build"))
    File.write(File.join(@dir, "index.html"), "ok")
  end
  after { FileUtils.rm_rf(@dir) }

  it "yields itself, restarts the serve command on request and stops it at the end" do
    serve_command = ["/bin/sh", "-c", "echo started >> starts.txt; exec sleep 60"]
    server = AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: @dir, serve_command: serve_command, url: "file://#{@dir}/index.html")
    yielded = nil
    server.perform do |serving|
      yielded = serving
      sleep 0.3
      serving.restart
      sleep 0.3
    end
    assert_same server, yielded
    assert_equal ["started"] * 2, File.readlines(File.join(@dir, "starts.txt"), chomp: true)
    assert_nil server.instance_variable_get(:@pid)
  end

  # December 2026: relays a playtest or soak started under --serve outlived
  # their cluster-pool jobs on m4-mini-01 and m4-mini-02 and held their ports.
  it "stops a serve command that ignores TERM, with KILL after the grace" do
    mark = rand(70_000..99_999)
    serve_command = ["/usr/bin/ruby", "-e", "trap('TERM', 'IGNORE'); exec('/bin/sleep', '#{mark}')"]
    server = AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: @dir, serve_command: serve_command, url: "file://#{@dir}/index.html")
    stopping = Thread.new { server.perform { sleep 0.5 } }
    assert stopping.join(20), "the serve command was still being waited for 20 s after the run ended"
    assert_empty pids_running_sleep(mark)
  end

  it "stops the serve command when the tool itself is killed (KILL runs no ensure)" do
    mark = rand(70_000..99_999)
    tool = <<~RUBY
      require #{File.expand_path("../playtest", __dir__).inspect}
      AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: #{@dir.inspect},
        serve_command: ["/bin/sh", "-c", "exec /bin/sleep #{mark}"], url: "file://#{@dir}/index.html").perform do
        puts "serving"
        STDOUT.flush
        sleep 600
      end
    RUBY
    IO.popen([RbConfig.ruby, "-e", tool]) do |io|
      assert_equal "serving", io.gets.to_s.chomp
      refute_empty pids_running_sleep(mark)
      Process.kill("KILL", io.pid)
    end
    deadline = Time.now + 15
    sleep 0.2 while pids_running_sleep(mark).any? && Time.now < deadline
    assert_empty pids_running_sleep(mark), "the serve command outlived the killed tool"
  end

  it "lets steps restart the relay only under --serve" do
    playtest = AmberGameKit::Tooling::Playtest.new(url: "http://127.0.0.1:1/", phone_factory: ->(_label, _options) {})
    refute playtest.serving?
    assert_raises(AmberGameKit::Tooling::Refusal) { playtest.restart_server }
    restarts = []
    server = Object.new
    server.define_singleton_method(:restart) { restarts << :restart }
    serving = AmberGameKit::Tooling::Playtest.new(url: "http://127.0.0.1:1/", phone_factory: ->(_label, _options) {}, server: server)
    assert serving.serving?
    serving.restart_server
    assert_equal [:restart], restarts
  end
end

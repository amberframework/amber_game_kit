require_relative "spec_helper"
require_relative "../chrome_pipe"

# ChromePipe#tilt drives the sensor Chrome turns into devicemotion events.
class ChromePipeTiltSpec < Minitest::Test
  # A ChromePipe that records its DevTools calls instead of starting Chrome.
  class RecordingPipe < ChromePipe
    attr_reader :list_of_calls

    def initialize
      @list_of_calls = []
    end

    def page(method, params = {})
      @list_of_calls << [method, params]
      {}
    end
  end

  def test_tilt_overrides_the_accelerometer_once_then_sends_readings
    pipe = RecordingPipe.new
    pipe.tilt(gravity_x: 3.0, gravity_y: 9.0, gravity_z: 1.0)
    pipe.tilt(gravity_x: 4.0, gravity_y: 8.0)
    assert_equal [["Emulation.setSensorOverrideEnabled", { enabled: true, type: "accelerometer" }],
                  ["Emulation.setSensorOverrideReadings", { type: "accelerometer", reading: { xyz: { x: 3.0, y: 9.0, z: 1.0 } } }],
                  ["Emulation.setSensorOverrideReadings", { type: "accelerometer", reading: { xyz: { x: 4.0, y: 8.0, z: 9.8 } } }]],
                 pipe.list_of_calls
  end
end

# A command fails when Chrome does not reply within the deadline.
class ChromePipeReplyDeadlineSpec < Minitest::Test
  # A ChromePipe wired to local pipes, with a short deadline, instead of Chrome.
  class SilentPipe < ChromePipe
    attr_reader :from_test, :to_test

    def initialize(reply_seconds)
      @label = "silent"
      @buffer = +""
      @next_id = 0
      @to_chrome = File.open(File::NULL, "w")
      @from_chrome, @to_test = IO.pipe
      @reply_seconds = reply_seconds
    end

    private

    # Shortens the deadline command set, so the spec waits a moment, not a minute.
    def read_message
      @reply_deadline = Time.now + @reply_seconds if @reply_deadline && @reply_deadline - Time.now > @reply_seconds
      super
    end
  end

  def test_a_command_without_a_reply_fails_at_the_deadline
    pipe = SilentPipe.new(0.2)
    started = Time.now
    error = assert_raises(RuntimeError) { pipe.command("Runtime.evaluate") }
    assert_match(/silent: no reply from Chrome within 60 s/, error.message)
    assert_operator Time.now - started, :<, 5
  end

  def test_a_command_returns_the_reply_that_arrives_in_time
    pipe = SilentPipe.new(5)
    pipe.to_test.write(JSON.generate(id: 1, result: { "value" => 7 }) + "\0")
    assert_equal({ "value" => 7 }, pipe.command("Runtime.evaluate"))
  end
end

# ChromePipe.chrome_binary runs only the pinned Chrome for Testing.
class ChromePipeBinarySpec < Minitest::Test
  include ToolingSpecHelper

  def setup
    @dir = Dir.mktmpdir
    @lock = JSON.parse(File.read(File.join(kit_root, "toolchain.lock.json")))
    @lock["toolchain_home"] = File.join(@dir, "home")
    @pinned = File.join(AmberGameKit::Tooling.default_toolchain_dir(@lock), @lock["chrome_for_testing"]["executable"])
    @locked_line = "Google Chrome for Testing #{@lock["chrome_for_testing"]["version"]}"
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def binary(env = {}, version_line = nil)
    ChromePipe.chrome_binary(env: env, lock: @lock, version_line_of: ->(_path) { version_line })
  end

  def test_refuses_when_the_pinned_chrome_is_missing
    message = assert_raises(AmberGameKit::Tooling::Refusal) { binary }.message
    assert_match(/the pinned Google Chrome for Testing 158\.0\.8127\.88 is not at .*fetch_wasm_toolchain.rb --chrome/, message)
  end

  def test_runs_the_pinned_chrome
    write_file(@pinned, "chrome")
    assert_equal @pinned, binary
  end

  def test_refuses_an_override_whose_version_differs_from_the_lock
    write_file(@pinned, "chrome")
    message = assert_raises(AmberGameKit::Tooling::Refusal) do
      binary({ "AMBER_GAME_KIT_CHROME" => "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" }, "Google Chrome 158.0.8127.90")
    end.message
    assert_match(/prints "Google Chrome 158\.0\.8127\.90"; toolchain.lock.json pins "Google Chrome for Testing 158\.0\.8127\.88"/, message)
  end

  def test_runs_the_pinned_chrome_headless_shell_and_refuses_when_it_is_missing
    message = assert_raises(AmberGameKit::Tooling::Refusal) { ChromePipe.chrome_headless_shell_binary(lock: @lock) }.message
    assert_match(/the pinned chrome-headless-shell 158\.0\.8127\.36 is not at .*fetch_wasm_toolchain.rb --chrome-headless-shell/, message)
    shell = File.join(AmberGameKit::Tooling.default_toolchain_dir(@lock), @lock["chrome_headless_shell"]["executable"])
    write_file(shell, "shell")
    assert_equal shell, ChromePipe.chrome_headless_shell_binary(lock: @lock)
  end

  def test_runs_an_override_that_prints_the_locked_version
    _out, error = capture_io { assert_equal "/opt/cft/chrome", binary({ "AMBER_GAME_KIT_CHROME" => "/opt/cft/chrome" }, @locked_line) }
    assert_match(/using AMBER_GAME_KIT_CHROME/, error)
  end
end

# Issue #3: every harness Chrome stays off the macOS login keychain, and
# AMBER_GAME_KIT_CHROME_FLAGS adds its switches after the kit's own.
class ChromePipeLaunchArgumentsSpec < Minitest::Test
  def arguments(env = {})
    ChromePipe.list_of_launch_arguments(profile_dir: "/tmp/profile", width: 390, height: 844, env: env)
  end

  def test_launches_with_the_mock_keychain_and_the_basic_password_store
    list = arguments
    assert_includes list, "--use-mock-keychain"
    assert_includes list, "--password-store=basic"
    assert_equal ["--headless=new", "--remote-debugging-pipe", "--user-data-dir=/tmp/profile"], list.first(3)
    assert_equal "--window-size=390,844", list.last
  end

  def test_extra_flags_come_after_the_kits_own
    list = arguments({ "AMBER_GAME_KIT_CHROME_FLAGS" => "--use-angle=metal  --enable-gpu-rasterization",
                       "AMBER_GAME_KIT_CHROME_TRUSTED_SPKI" => "abc=" })
    assert_equal ["--ignore-certificate-errors-spki-list=abc=", "--use-angle=metal", "--enable-gpu-rasterization"], list.last(3)
    assert_operator list.index("--password-store=basic"), :<, list.index("--use-angle=metal")
    assert_equal 1, list.count("--use-mock-keychain")
  end
end

# Review 4 (R4-1): a second window of the same Chrome shares its profile.
class ChromePipeTabSpec < Minitest::Test
  class CommandRecordingPipe < ChromePipe
    attr_reader :list_of_commands

    def initialize
      @list_of_commands = []
      @label = "phone"
    end

    def command(method, params = {}, session = nil)
      @list_of_commands << [method, params, session]
      case method
      when "Target.createTarget" then { "targetId" => "target-2" }
      when "Target.attachToTarget" then { "sessionId" => "session-2" }
      when "Runtime.evaluate" then { "result" => { "value" => 7 } }
      else {}
      end
    end
  end

  def test_open_tab_opens_a_new_window_in_the_same_browser_and_closes_only_it
    pipe = CommandRecordingPipe.new
    tab = pipe.open_tab(label: "second-window")
    assert_equal ["Target.createTarget", { url: "about:blank", newWindow: true }, nil], pipe.list_of_commands[0]
    assert_equal ["Target.attachToTarget", { targetId: "target-2", flatten: true }, nil], pipe.list_of_commands[1]
    assert_equal 7, tab.eval("1 + 6")
    assert_equal "session-2", pipe.list_of_commands.last[2]
    tab.close
    assert_equal ["Target.closeTarget", { targetId: "target-2" }, nil], pipe.list_of_commands.last
  end

  def test_offline_is_a_network_preset
    assert_equal true, ChromePipe::NETWORK_BY_NAME.fetch("offline")[:offline]
  end
end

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

  # An unpacked chrome-headless-shell and the receipt fetch_wasm_toolchain.rb
  # writes for it (the lock's download sha256, the tree's sha256 as it
  # stands now); returns the executable's path.
  def unpack_chrome_headless_shell
    toolchain_dir = AmberGameKit::Tooling.default_toolchain_dir(@lock)
    pin = @lock["chrome_headless_shell"]
    shell = File.join(toolchain_dir, pin["executable"])
    write_file(shell, "shell")
    write_file(File.join(toolchain_dir, pin["install_as"], "resources.pak"), "resources")
    tree_sha = AmberGameKit::Tooling.tree_sha256(File.join(toolchain_dir, pin["install_as"]))
    File.write(File.join(toolchain_dir, "toolchain_receipt.json"),
               JSON.generate("sha256_by_name" => { "chrome_headless_shell" => pin["sha256"] },
                             "tree_sha256_by_name" => { "chrome_headless_shell" => tree_sha }))
    shell
  end

  def headless_shell_refusal
    assert_raises(AmberGameKit::Tooling::Refusal) { ChromePipe.chrome_headless_shell_binary(lock: @lock) }.message
  end

  def test_runs_the_pinned_chrome_headless_shell_and_refuses_when_it_is_missing
    assert_match(/the pinned chrome-headless-shell 158\.0\.8127\.36 is not at .*fetch_wasm_toolchain.rb --chrome-headless-shell/, headless_shell_refusal)
    shell = unpack_chrome_headless_shell
    assert_equal shell, ChromePipe.chrome_headless_shell_binary(lock: @lock)
  end

  # kit#20 review 2 MINOR 2: the tree is hashed again before every launch.
  def test_refuses_a_chrome_headless_shell_tree_changed_after_unpacking
    shell = unpack_chrome_headless_shell
    File.open(File.join(File.dirname(shell), "resources.pak"), "ab") { |file| file.write("x") }
    assert_match(%r{chrome-headless-shell hashes to \h{64}, the receipt recorded \h{64} at unpacking; delete it and run .*--chrome-headless-shell}, headless_shell_refusal)
  end

  def test_refuses_a_chrome_headless_shell_whose_receipt_does_not_match_the_lock
    unpack_chrome_headless_shell
    receipt_path = File.join(AmberGameKit::Tooling.default_toolchain_dir(@lock), "toolchain_receipt.json")
    receipt = JSON.parse(File.read(receipt_path))
    receipt["sha256_by_name"]["chrome_headless_shell"] = "f" * 64
    File.write(receipt_path, JSON.generate(receipt))
    assert_match(/records chrome-headless-shell fetched with sha256 "f{64}", the lock pins \h{64}/, headless_shell_refusal)
    receipt["sha256_by_name"]["chrome_headless_shell"] = @lock["chrome_headless_shell"]["sha256"]
    receipt.delete("tree_sha256_by_name")
    File.write(receipt_path, JSON.generate(receipt))
    assert_match(/has no tree sha256 for chrome-headless-shell/, headless_shell_refusal)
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

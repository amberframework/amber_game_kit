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

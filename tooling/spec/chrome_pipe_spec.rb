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

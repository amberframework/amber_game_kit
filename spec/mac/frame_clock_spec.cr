require "./spec_helper"

describe AmberGameKit::Mac::FrameClock do
  it "clamps a frame's elapsed time like the page and keeps the intervals" do
    clock = AmberGameKit::Mac::FrameClock.new
    clock.elapsed_ms_from(0.0).should eq 0.0
    clock.elapsed_ms_from(16.7).should eq 16.7
    clock.elapsed_ms_from(400.0).should eq AmberGameKit::Mac::FrameClock::MAX_ELAPSED_MS
    clock.elapsed_ms_from(Float64::NAN).should eq 0.0
    clock.list_of_interval_ms.should eq [16.7, 400.0]
  end

  it "answers a percentile from the nearest rank" do
    list = (1..100).map(&.to_f64)
    AmberGameKit::Mac::FrameClock.percentile(list, 0.5).should eq 51.0
    AmberGameKit::Mac::FrameClock.percentile(list, 0.95).should eq 95.0
    AmberGameKit::Mac::FrameClock.percentile([] of Float64, 0.95).should eq 0.0
  end
end

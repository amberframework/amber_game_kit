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
end

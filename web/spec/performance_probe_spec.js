import { describe, it, expect } from "./support/runner.js";
import { PerformanceProbe, installPerformanceProbe, percentile, KIT_PROBE_VERSION } from "../kit/performance_probe.js";

function fakeClock() {
  const clock = { at: 1000, now: () => clock.at, tick(ms) { clock.at += ms; } };
  return clock;
}

const CONTRACT_KEYS = [
  "kit_probe_version", "frame_work_ms", "frame_interval_ms", "long_animation_frame_count",
  "long_animation_frame_over_budget_count", "list_of_response_samples", "first_playable_at_ms",
  "world_drawn_at_ms", "wasm_memory_bytes", "wasm_memory_peak_bytes",
];

describe("performance_probe", () => {
  it("reports exactly the contract keys with the contract types", () => {
    const clock = fakeClock();
    const probe = new PerformanceProbe({ now: clock.now, memoryBytes: () => 65536, observeLongAnimationFrames: false });
    probe.frameStarted(); clock.tick(4); probe.frameEnded();
    const id = probe.inputArrived("button", "keyboard");
    clock.tick(12);
    probe.responded(id);
    probe.firstPlayable();
    probe.worldDrawn();
    const report = JSON.parse(JSON.stringify(probe.report()));
    expect(Object.keys(report).sort()).toEqual([...CONTRACT_KEYS].sort());
    expect(report.kit_probe_version).toBe(KIT_PROBE_VERSION);
    expect(KIT_PROBE_VERSION).toBe(1);
    expect(report.frame_work_ms).toEqual([4]);
    expect(report.frame_interval_ms).toEqual([]);
    expect(Number.isInteger(report.long_animation_frame_count)).toBeTruthy();
    expect(Number.isInteger(report.long_animation_frame_over_budget_count)).toBeTruthy();
    expect(report.list_of_response_samples).toEqual([{ action_kind: "button", device: "keyboard", response_ms: 12 }]);
    expect(report.first_playable_at_ms).toBe(1016);
    expect(report.world_drawn_at_ms).toBe(1016);
    expect(report.wasm_memory_bytes).toBe(65536);
    expect(report.wasm_memory_peak_bytes).toBe(65536);
  });

  it("starts with null playable and drawn times", () => {
    const report = new PerformanceProbe({ observeLongAnimationFrames: false }).report();
    expect(report.first_playable_at_ms).toBeNull();
    expect(report.world_drawn_at_ms).toBeNull();
  });

  it("times frame work from frameStarted to frameEnded and intervals between starts", () => {
    const clock = fakeClock();
    const probe = new PerformanceProbe({ now: clock.now, observeLongAnimationFrames: false });
    for (const work of [3, 5, 7]) {
      probe.frameStarted(); clock.tick(work); probe.frameEnded(); clock.tick(16 - work);
    }
    const report = probe.report();
    expect(report.frame_work_ms).toEqual([3, 5, 7]);
    expect(report.frame_interval_ms).toEqual([16, 16]);
  });

  it("answers nearest-rank percentiles", () => {
    const list = Array.from({ length: 100 }, (_, index) => index + 1);
    expect(percentile(list, 95)).toBe(95);
    expect(percentile(list, 99)).toBe(99);
    expect(percentile(list, 50)).toBe(50);
    expect(percentile([10, 1, 5], 95)).toBe(10);
    expect(percentile([7], 99)).toBe(7);
    expect(percentile([], 95)).toBeNull();
  });

  it("gives frame-work percentiles a budget check can read", () => {
    const clock = fakeClock();
    const probe = new PerformanceProbe({ now: clock.now, observeLongAnimationFrames: false });
    for (let index = 0; index < 200; index += 1) {
      probe.frameStarted(); clock.tick(index < 190 ? 8 : 40); probe.frameEnded();
    }
    const work = probe.report().frame_work_ms;
    expect(percentile(work, 95)).toBe(8);
    expect(percentile(work, 99)).toBe(40);
  });

  it("counts a response only once and only for a known input", () => {
    const clock = fakeClock();
    const probe = new PerformanceProbe({ now: clock.now, observeLongAnimationFrames: false });
    const id = probe.inputArrived("axis2", "touch");
    clock.tick(30);
    expect(probe.responded(id)).toBeTruthy();
    expect(probe.responded(id)).toBeFalsy();
    expect(probe.responded(9999)).toBeFalsy();
    expect(probe.report().list_of_response_samples.length).toBe(1);
  });

  it("refuses action kinds and devices outside the contract", () => {
    const probe = new PerformanceProbe({ observeLongAnimationFrames: false });
    expect(() => probe.inputArrived("swipe", "touch")).toThrow(/action kind/);
    expect(() => probe.inputArrived("button", "mouse")).toThrow(/device/);
    for (const device of ["keyboard", "touch", "pointer", "tilt", "gamepad", "stick"]) probe.inputArrived("axis1", device);
  });

  it("counts long animation frames and those over 16.7 ms", () => {
    const probe = new PerformanceProbe({ observeLongAnimationFrames: false });
    probe.countLongAnimationFrame(12);
    probe.countLongAnimationFrame(16.7);
    probe.countLongAnimationFrame(52);
    const report = probe.report();
    expect(report.long_animation_frame_count).toBe(3);
    expect(report.long_animation_frame_over_budget_count).toBe(1);
  });

  it("observes long-animation-frame entries where Chrome supports them", () => {
    const probe = new PerformanceProbe();
    const supported = (PerformanceObserver.supportedEntryTypes || []).includes("long-animation-frame");
    expect(Boolean(probe.observer)).toBe(supported);
    expect(supported).toBeTruthy();
    probe.observer.disconnect();
  });

  it("keeps the memory peak across frames", () => {
    let bytes = 1 << 20;
    const probe = new PerformanceProbe({ memoryBytes: () => bytes, observeLongAnimationFrames: false });
    probe.frameStarted(); probe.frameEnded();
    bytes = 3 << 20;
    probe.frameStarted(); probe.frameEnded();
    bytes = 2 << 20;
    const report = probe.report();
    expect(report.wasm_memory_bytes).toBe(2 << 20);
    expect(report.wasm_memory_peak_bytes).toBe(3 << 20);
  });

  it("reset clears samples but keeps the first playable time", () => {
    const clock = fakeClock();
    const probe = new PerformanceProbe({ now: clock.now, observeLongAnimationFrames: false });
    probe.firstPlayable();
    probe.frameStarted(); clock.tick(5); probe.frameEnded();
    probe.inputArrived("tap_target", "pointer");
    clock.tick(100);
    probe.firstPlayable();
    probe.reset();
    const report = probe.report();
    expect(report.frame_work_ms).toEqual([]);
    expect(report.list_of_response_samples).toEqual([]);
    expect(report.first_playable_at_ms).toBe(1000);
  });

  it("installPerformanceProbe exposes window.amberGameKitProbe reading the rules memory", () => {
    const rules = { memoryBytes: () => 131072 };
    const probe = installPerformanceProbe(rules, { observeLongAnimationFrames: false });
    expect(window.amberGameKitProbe).toBe(probe);
    expect(window.amberGameKitProbe.report().wasm_memory_bytes).toBe(131072);
  });
});

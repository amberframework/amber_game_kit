import { describe, it, expect } from "./support/runner.js";
import { ActionInput } from "../kit/input/action_input.js";
import { PerformanceProbe } from "../kit/performance_probe.js";

const MANIFEST = [
  { name: "move", kind: "axis2" },
  { name: "steer", kind: "axis1" },
  { name: "throttle", kind: "axis1" },
  { name: "use", kind: "button" },
  { name: "menu", kind: "button" },
  { name: "walk_to", kind: "tap_target" },
];

function quietProbe() {
  const clock = { at: 0 };
  const probe = new PerformanceProbe({ now: () => clock.at, observeLongAnimationFrames: false });
  return { probe, clock };
}

describe("action_input", () => {
  it("answers rest values for every action before any input", () => {
    const frame = new ActionInput({ manifest: MANIFEST }).poll();
    expect(frame.values).toEqual({
      move: { x: 0, y: 0 }, steer: 0, throttle: 0,
      use: { isHeld: false, wasPressed: false }, menu: { isHeld: false, wasPressed: false }, walk_to: [],
    });
  });

  it("merges axes across devices by taking the one pushed furthest", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.setAxis("keyboard", "move", { x: 1, y: 0 });
    input.setAxis("stick", "move", { x: 0, y: 0.4 });
    input.setAxis("tilt", "steer", 0.3);
    input.setAxis("stick", "steer", -0.8);
    let frame = input.poll();
    expect(frame.values.move).toEqual({ x: 1, y: 0 });
    expect(frame.deviceByAction.move).toBe("keyboard");
    expect(frame.values.steer).toBe(-0.8);
    expect(frame.deviceByAction.steer).toBe("stick");
    input.setAxis("keyboard", "move", { x: 0, y: 0 });
    frame = input.poll();
    expect(frame.values.move).toEqual({ x: 0, y: 0.4 });
    expect(frame.deviceByAction.move).toBe("stick");
  });

  it("never lets two devices add up past unit length", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.setAxis("gamepad", "move", { x: 3, y: 4 });
    const move = input.poll().values.move;
    expect(Math.hypot(move.x, move.y)).toBeCloseTo(1);
    input.setAxis("gamepad", "steer", 2);
    expect(input.poll().values.steer).toBe(1);
  });

  it("holds a button while any device holds it", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.press("keyboard", "use");
    input.press("gamepad", "use");
    input.release("keyboard", "use");
    expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: true });
    expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: false });
    input.release("gamepad", "use");
    expect(input.poll().values.use).toEqual({ isHeld: false, wasPressed: false });
  });

  it("keeps a press that is released before the next frame", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.press("touch", "use");
    input.release("touch", "use");
    expect(input.poll().values.use).toEqual({ isHeld: false, wasPressed: true });
  });

  it("queues taps until the next poll", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.tap("touch", "walk_to", { x: 10, y: 20 });
    input.tap("pointer", "walk_to", { x: 30, y: 40 });
    expect(input.poll().values.walk_to).toEqual([{ x: 10, y: 20, device: "touch" }, { x: 30, y: 40, device: "pointer" }]);
    expect(input.poll().values.walk_to).toEqual([]);
  });

  it("answers rest values and drops presses while blocked", () => {
    let isBlocked = true;
    const input = new ActionInput({ manifest: MANIFEST, isBlocked: () => isBlocked });
    input.setAxis("keyboard", "move", { x: 1, y: 0 });
    input.press("keyboard", "use");
    input.tap("touch", "walk_to", { x: 1, y: 1 });
    const frame = input.poll();
    expect(frame.values.move).toEqual({ x: 0, y: 0 });
    expect(frame.values.use.wasPressed).toBeFalsy();
    expect(frame.values.walk_to).toEqual([]);
    isBlocked = false;
    expect(input.poll().values.move).toEqual({ x: 1, y: 0 });
  });

  it("ignores actions the manifest does not declare", () => {
    const input = new ActionInput({ manifest: [{ name: "move", kind: "axis2" }] });
    input.press("keyboard", "use");
    input.setAxis("keyboard", "steer", 1);
    expect(Object.keys(input.poll().values)).toEqual(["move"]);
  });

  it("stamps each input leaving rest on the probe and answers it after the draw", () => {
    const { probe, clock } = quietProbe();
    const input = new ActionInput({ manifest: MANIFEST, probe });
    input.setAxis("keyboard", "move", { x: 1, y: 0 });
    input.setAxis("keyboard", "move", { x: 0.7, y: 0.7 }); // still off rest: no second sample
    input.press("gamepad", "use");
    input.tap("touch", "walk_to", { x: 1, y: 2 });
    input.setAxis("tilt", "steer", 0.5);
    clock.at = 20;
    input.poll();
    clock.at = 35;
    input.frameDrawn();
    const samples = probe.report().list_of_response_samples;
    expect(samples).toEqual([
      { action_kind: "axis2", device: "keyboard", response_ms: 35 },
      { action_kind: "button", device: "gamepad", response_ms: 35 },
      { action_kind: "tap_target", device: "touch", response_ms: 35 },
      { action_kind: "axis1", device: "tilt", response_ms: 35 },
    ]);
    input.frameDrawn();
    expect(probe.report().list_of_response_samples.length).toBe(4);
  });

  it("answers inputs only after the frame that polled them is drawn", () => {
    const { probe, clock } = quietProbe();
    const input = new ActionInput({ manifest: MANIFEST, probe });
    input.press("keyboard", "use");
    input.frameDrawn(); // a frame drawn before the poll saw the press
    expect(probe.report().list_of_response_samples.length).toBe(0);
    input.poll();
    clock.at = 16;
    input.frameDrawn();
    expect(probe.report().list_of_response_samples.length).toBe(1);
  });

  it("releaseAll lets go of a device's buttons and axes", () => {
    const input = new ActionInput({ manifest: MANIFEST });
    input.press("gamepad", "use");
    input.setAxis("gamepad", "move", { x: 1, y: 0 });
    input.poll();
    input.releaseAll("gamepad");
    const frame = input.poll();
    expect(frame.values.use.isHeld).toBeFalsy();
    expect(frame.values.move).toEqual({ x: 0, y: 0 });
  });
});

import { describe, it, expect } from "./support/runner.js";
import { ActionInput } from "../kit/input/action_input.js";
import { PointerDevice, DRAG_FULL_CSS } from "../kit/input/pointer.js";
import { ThumbStick } from "../kit/input/thumb_stick.js";

const MANIFEST = [
  { name: "move", kind: "axis2" },
  { name: "steer", kind: "axis1" },
  { name: "throttle", kind: "axis1" },
  { name: "use", kind: "button" },
  { name: "walk_to", kind: "tap_target" },
];

function box(tag, left, top, size) {
  const element = document.createElement(tag);
  Object.assign(element.style, { position: "fixed", left: `${left}px`, top: `${top}px`, width: `${size}px`, height: `${size}px` });
  document.getElementById("fixture").appendChild(element);
  return element;
}

function pointer(element, type, x, y, { id = 1, pointerType = "touch" } = {}) {
  element.dispatchEvent(new PointerEvent(type, { pointerId: id, pointerType, clientX: x, clientY: y, bubbles: true, cancelable: true }));
}

describe("touch input", () => {
  it("turns a short tap on the play field into a tap_target through the renderer", () => {
    document.getElementById("fixture").innerHTML = "";
    const canvas = box("canvas", 0, 0, 200);
    const renderer = { pageToWorld: (x, y) => ({ x: x / 2, y: y / 2 }) };
    const input = new ActionInput({ manifest: MANIFEST });
    input.addDevice(new PointerDevice({ canvas, renderer }));
    pointer(canvas, "pointerdown", 40, 60);
    pointer(canvas, "pointerup", 42, 61);
    expect(input.poll().values.walk_to).toEqual([{ x: 21, y: 30.5, device: "touch" }]);
  });

  it("steers axis2 with a drag, and a mouse reports as pointer", () => {
    document.getElementById("fixture").innerHTML = "";
    const canvas = box("canvas", 0, 0, 300);
    const input = new ActionInput({ manifest: MANIFEST });
    input.addDevice(new PointerDevice({ canvas }));
    pointer(canvas, "pointerdown", 100, 100, { pointerType: "mouse" });
    pointer(canvas, "pointermove", 100 + DRAG_FULL_CSS / 2, 100, { pointerType: "mouse" });
    let frame = input.poll();
    expect(frame.values.move.x).toBeCloseTo(0.5);
    expect(frame.deviceByAction.move).toBe("pointer");
    pointer(canvas, "pointermove", 100 + DRAG_FULL_CSS * 3, 100, { pointerType: "mouse" });
    expect(input.poll().values.move.x).toBeCloseTo(1);
    pointer(canvas, "pointerup", 100 + DRAG_FULL_CSS * 3, 100, { pointerType: "mouse" });
    frame = input.poll();
    expect(frame.values.move).toEqual({ x: 0, y: 0 });
    expect(frame.values.walk_to).toEqual([]);
  });

  it("steers toward the finger from the player's feet when the game gives them", () => {
    document.getElementById("fixture").innerHTML = "";
    const canvas = box("canvas", 0, 0, 300);
    const renderer = { pageToWorld: (x, y) => ({ x, y }) };
    const input = new ActionInput({ manifest: MANIFEST });
    input.addDevice(new PointerDevice({ canvas, renderer, playerFeet: () => ({ x: 100, y: 100 }) }));
    pointer(canvas, "pointerdown", 100, 150);
    pointer(canvas, "pointermove", 100, 200);
    expect(input.poll().values.move).toEqual({ x: 0, y: 1 });
  });

  it("presses the big action button and holds the pedal", () => {
    document.getElementById("fixture").innerHTML = "";
    const canvas = box("canvas", 0, 0, 100);
    const actionButton = box("button", 200, 0, 60);
    const pedal = box("button", 300, 0, 60);
    const input = new ActionInput({ manifest: MANIFEST });
    input.addDevice(new PointerDevice({ canvas, actionButton, pedal }));
    pointer(actionButton, "pointerdown", 230, 30, { id: 2 });
    pointer(pedal, "pointerdown", 330, 30, { id: 3 });
    let frame = input.poll();
    expect(frame.values.use).toEqual({ isHeld: true, wasPressed: true });
    expect(frame.values.throttle).toBe(1);
    pointer(actionButton, "pointerup", 230, 30, { id: 2 });
    pointer(pedal, "pointerup", 330, 30, { id: 3 });
    frame = input.poll();
    expect(frame.values.use.isHeld).toBeFalsy();
    expect(frame.values.throttle).toBe(0);
  });

  it("drives axis2 and steer from the thumb stick, as device stick", () => {
    document.getElementById("fixture").innerHTML = "";
    const base = box("div", 0, 0, 120);
    const knob = document.createElement("div");
    base.appendChild(knob);
    const input = new ActionInput({ manifest: MANIFEST });
    input.addDevice(new ThumbStick({ base, knob, axis2Action: "move", axis1Action: "steer", radiusCss: 50 }));
    pointer(base, "pointerdown", 60 + 25, 60);
    let frame = input.poll();
    expect(frame.values.move.x).toBeCloseTo(0.5);
    expect(frame.values.steer).toBeCloseTo(0.5);
    expect(frame.deviceByAction.steer).toBe("stick");
    expect(knob.style.transform).toBe("translate(25px, 0px)");
    pointer(base, "pointermove", 60, 60 + 200);
    expect(input.poll().values.move.y).toBeCloseTo(1);
    pointer(base, "pointermove", 62, 61);
    expect(input.poll().values.move).toEqual({ x: 0, y: 0 });
    pointer(base, "pointerup", 62, 61);
    expect(input.poll().values.steer).toBe(0);
  });
});

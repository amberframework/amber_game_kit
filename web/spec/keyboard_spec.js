import { describe, it, expect } from "./support/runner.js";
import { ActionInput } from "../kit/input/action_input.js";
import { KeyboardDevice, defaultKeyboardBindings } from "../kit/input/keyboard.js";

const MANIFEST = [
  { name: "move", kind: "axis2" },
  { name: "steer", kind: "axis1" },
  { name: "throttle", kind: "axis1" },
  { name: "use", kind: "button" },
  { name: "menu", kind: "button" },
];

function setUp(manifest = MANIFEST, overrides = {}) {
  const target = new EventTarget();
  const input = new ActionInput({ manifest });
  input.addDevice(new KeyboardDevice({ bindings: defaultKeyboardBindings(manifest, overrides), target }));
  const down = (code, extra = {}) => target.dispatchEvent(new KeyboardEvent("keydown", { code, cancelable: true, ...extra }));
  const up = (code) => target.dispatchEvent(new KeyboardEvent("keyup", { code }));
  return { input, target, down, up };
}

describe("keyboard", () => {
  it("binds arrows and WASD to axis2, Space and Enter to the first button, Escape to menu", () => {
    const bindings = defaultKeyboardBindings(MANIFEST);
    expect(bindings.ArrowRight.find((b) => b.action === "move").value).toEqual([1, 0]);
    expect(bindings.KeyW.find((b) => b.action === "move").value).toEqual([0, -1]);
    expect(bindings.Space).toEqual([{ action: "use", value: true }]);
    expect(bindings.Enter).toEqual([{ action: "use", value: true }]);
    expect(bindings.Escape).toEqual([{ action: "menu", value: true }]);
    expect(bindings.KeyA.find((b) => b.action === "steer").value).toBe(-1);
    expect(bindings.ArrowUp.find((b) => b.action === "throttle").value).toBe(1);
  });

  it("drives axis2 with held keys, cut to unit length on a diagonal", () => {
    const { input, down, up } = setUp();
    down("ArrowRight");
    expect(input.poll().values.move).toEqual({ x: 1, y: 0 });
    down("KeyS");
    const move = input.poll().values.move;
    expect(move.x).toBeCloseTo(Math.SQRT1_2);
    expect(move.y).toBeCloseTo(Math.SQRT1_2);
    up("ArrowRight");
    up("KeyS");
    expect(input.poll().values.move).toEqual({ x: 0, y: 0 });
  });

  it("cancels opposite keys", () => {
    const { input, down } = setUp();
    down("ArrowLeft");
    down("ArrowRight");
    expect(input.poll().values.move).toEqual({ x: 0, y: 0 });
  });

  it("drives steer with left/right and A/D, throttle with up and W", () => {
    const { input, down, up } = setUp();
    down("KeyA");
    expect(input.poll().values.steer).toBe(-1);
    up("KeyA");
    down("ArrowRight");
    down("KeyW");
    const frame = input.poll();
    expect(frame.values.steer).toBe(1);
    expect(frame.values.throttle).toBe(1);
  });

  it("presses the action button once per key press, ignoring auto-repeat", () => {
    const { input, down, up } = setUp();
    down("Space");
    expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: true });
    down("Space", { repeat: true });
    expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: false });
    up("Space");
    expect(input.poll().values.use).toEqual({ isHeld: false, wasPressed: false });
    down("Enter");
    expect(input.poll().values.use.wasPressed).toBeTruthy();
  });

  it("keeps a button held while another key bound to it is still down", () => {
    const { input, down, up } = setUp();
    down("Space");
    down("Enter");
    up("Space");
    expect(input.poll().values.use.isHeld).toBeTruthy();
  });

  it("stops the page from scrolling on bound keys only", () => {
    const { target } = setUp();
    const bound = new KeyboardEvent("keydown", { code: "ArrowDown", cancelable: true });
    target.dispatchEvent(bound);
    expect(bound.defaultPrevented).toBeTruthy();
    const unbound = new KeyboardEvent("keydown", { code: "KeyQ", cancelable: true });
    target.dispatchEvent(unbound);
    expect(unbound.defaultPrevented).toBeFalsy();
  });

  it("lets go of everything on blur", () => {
    const { input, target, down } = setUp();
    down("ArrowUp");
    down("Space");
    input.poll();
    target.dispatchEvent(new Event("blur"));
    const frame = input.poll();
    expect(frame.values.move).toEqual({ x: 0, y: 0 });
    expect(frame.values.use.isHeld).toBeFalsy();
  });

  it("takes a game's override bindings code by code", () => {
    const { input, down } = setUp(MANIFEST, { KeyE: [{ action: "use", value: true }], Space: [] });
    down("Space");
    expect(input.poll().values.use.wasPressed).toBeFalsy();
    down("KeyE");
    expect(input.poll().values.use.wasPressed).toBeTruthy();
  });
});

describe("keyboard shared bindings (config/bindings.json)", () => {
  const RALLY = [
    { name: "steer", kind: "axis1" },
    { name: "throttle", kind: "axis1" },
    { name: "honk", kind: "button" },
  ];

  it("gives exactly today's defaults when the game passes no bindings", () => {
    expect(defaultKeyboardBindings(RALLY, {})).toEqual(defaultKeyboardBindings(RALLY));
    expect(defaultKeyboardBindings(RALLY).ArrowUp).toEqual([{ action: "throttle", value: 1 }]);
  });

  it("replaces the keys of each action the file names and keeps the rest", () => {
    const shared = { actions: { honk: { keys: ["KeyH"] }, steer: { negative: ["KeyQ"], positive: ["KeyE"] } } };
    const bindings = defaultKeyboardBindings(RALLY, shared);
    expect(bindings.KeyH).toEqual([{ action: "honk", value: true }]);
    expect(bindings.Space).toBe(undefined);
    expect(bindings.ArrowLeft).toBe(undefined);
    expect(bindings.KeyQ).toEqual([{ action: "steer", value: -1 }]);
    expect(bindings.ArrowUp).toEqual([{ action: "throttle", value: 1 }]);
  });

  it("drives the rebound keys through the device", () => {
    const shared = { actions: { move: { left: ["KeyJ"], right: ["KeyL"], up: ["KeyI"], down: ["KeyK"] }, use: { keys: ["KeyE"] } } };
    const { input, down } = setUp(MANIFEST, shared);
    down("KeyL");
    expect(input.poll().values.move).toEqual({ x: 1, y: 0 });
    down("KeyE");
    expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: true });
  });

  it("refuses an undeclared action or a direction its kind does not have", () => {
    expect(() => defaultKeyboardBindings(RALLY, { actions: { hnok: { keys: ["Space"] } } })).toThrow();
    expect(() => defaultKeyboardBindings(RALLY, { actions: { honk: { negative: ["Space"] } } })).toThrow();
  });
});

import { describe, it, expect } from "./support/runner.js";
import { ActionInput } from "../kit/input/action_input.js";
import { GamepadDevice, defaultGamepadBindings, listenForGamepads, BUTTON_SOUTH, BUTTON_RIGHT_TRIGGER, BUTTON_START, BUTTON_DPAD_UP, BUTTON_DPAD_LEFT } from "../kit/input/gamepad.js";
import { PerformanceProbe } from "../kit/performance_probe.js";

const MANIFEST = [
  { name: "move", kind: "axis2" },
  { name: "steer", kind: "axis1" },
  { name: "throttle", kind: "axis1" },
  { name: "use", kind: "button" },
  { name: "menu", kind: "button" },
];

// A standard-mapping pad: 4 axes, 17 buttons.
function fakePad() {
  return {
    connected: true, mapping: "standard", index: 0,
    axes: [0, 0, 0, 0],
    buttons: Array.from({ length: 17 }, () => ({ pressed: false, value: 0 })),
  };
}

// Stubs navigator.getGamepads for the test, so the device's default reader is the one checked.
function withStubbedGamepads(listOfPads, body) {
  const original = Object.getOwnPropertyDescriptor(Navigator.prototype, "getGamepads");
  Object.defineProperty(navigator, "getGamepads", { configurable: true, value: () => listOfPads });
  try { return body(); } finally {
    delete navigator.getGamepads;
    if (original) expect(typeof navigator.getGamepads).toBe("function");
  }
}

function setUp(probe = null) {
  const input = new ActionInput({ manifest: MANIFEST, probe });
  input.addDevice(new GamepadDevice({ bindings: defaultGamepadBindings(MANIFEST) }));
  return input;
}

describe("gamepad", () => {
  it("maps the standard layout to the manifest", () => {
    expect(defaultGamepadBindings(MANIFEST)).toEqual({
      move: { stick: "left" }, steer: { stickX: "left" }, throttle: { button: BUTTON_RIGHT_TRIGGER, analog: true },
      use: { button: BUTTON_SOUTH }, menu: { button: BUTTON_START },
    });
  });

  it("reads the left stick through navigator.getGamepads with a dead zone", () => {
    const pad = fakePad();
    withStubbedGamepads([null, pad], () => {
      const input = setUp();
      pad.axes[0] = 0.1;
      pad.axes[1] = 0.05;
      expect(input.poll().values.move).toEqual({ x: 0, y: 0 });
      pad.axes[0] = 1;
      pad.axes[1] = 0;
      let frame = input.poll();
      expect(frame.values.move.x).toBeCloseTo(1);
      expect(frame.values.steer).toBeCloseTo(1);
      expect(frame.deviceByAction.move).toBe("gamepad");
      pad.axes[0] = -0.575;
      frame = input.poll();
      expect(frame.values.steer).toBeCloseTo(-0.5);
    });
  });

  it("lets the d-pad drive axis2", () => {
    const pad = fakePad();
    withStubbedGamepads([pad], () => {
      const input = setUp();
      pad.buttons[BUTTON_DPAD_UP] = { pressed: true, value: 1 };
      pad.buttons[BUTTON_DPAD_LEFT] = { pressed: true, value: 1 };
      const move = input.poll().values.move;
      expect(move.x).toBeCloseTo(-Math.SQRT1_2);
      expect(move.y).toBeCloseTo(-Math.SQRT1_2);
    });
  });

  it("presses the action on the south button once per press, and menu on start", () => {
    const pad = fakePad();
    withStubbedGamepads([pad], () => {
      const input = setUp();
      pad.buttons[BUTTON_SOUTH] = { pressed: true, value: 1 };
      expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: true });
      expect(input.poll().values.use).toEqual({ isHeld: true, wasPressed: false });
      pad.buttons[BUTTON_SOUTH] = { pressed: false, value: 0 };
      expect(input.poll().values.use.isHeld).toBeFalsy();
      pad.buttons[BUTTON_START] = { pressed: true, value: 1 };
      expect(input.poll().values.menu.wasPressed).toBeTruthy();
    });
  });

  it("reads throttle from the right trigger's analog value", () => {
    const pad = fakePad();
    withStubbedGamepads([pad], () => {
      const input = setUp();
      pad.buttons[BUTTON_RIGHT_TRIGGER] = { pressed: false, value: 0.4 };
      expect(input.poll().values.throttle).toBeCloseTo(0.4);
    });
  });

  it("lets go when the pad disappears", () => {
    const pad = fakePad();
    const listOfPads = [pad];
    withStubbedGamepads(listOfPads, () => {
      const input = setUp();
      pad.buttons[BUTTON_SOUTH] = { pressed: true, value: 1 };
      pad.axes[0] = 1;
      input.poll();
      listOfPads.length = 0;
      const frame = input.poll();
      expect(frame.values.use.isHeld).toBeFalsy();
      expect(frame.values.move).toEqual({ x: 0, y: 0 });
    });
  });

  it("stamps gamepad input on the probe", () => {
    const pad = fakePad();
    withStubbedGamepads([pad], () => {
      const probe = new PerformanceProbe({ observeLongAnimationFrames: false });
      const input = setUp(probe);
      pad.buttons[BUTTON_SOUTH] = { pressed: true, value: 1 };
      input.poll();
      input.frameDrawn();
      expect(probe.report().list_of_response_samples.map((sample) => [sample.action_kind, sample.device])).toEqual([["button", "gamepad"]]);
    });
  });

  it("tells the shared screen when a pad connects", () => {
    const target = new EventTarget();
    const listOfSeen = [];
    const stop = listenForGamepads((gamepad) => listOfSeen.push(gamepad.id), target);
    const event = new Event("gamepadconnected");
    event.gamepad = { id: "Xbox pad" };
    target.dispatchEvent(event);
    stop();
    target.dispatchEvent(event);
    expect(listOfSeen).toEqual(["Xbox pad"]);
  });
});

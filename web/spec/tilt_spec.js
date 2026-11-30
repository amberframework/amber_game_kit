import { describe, it, expect, wait } from "./support/runner.js";
import { ActionInput } from "../kit/input/action_input.js";
import { TiltDevice, screenRightAxis, leanAcrossScreen, gravityFromOrientation, steerFromLean, DEAD_ZONE, STICK_FALLBACK_MESSAGE } from "../kit/input/tilt.js";

const G = 9.81;
const MANIFEST = [{ name: "steer", kind: "axis1" }];

// The up-push a phone feels when its right side is tipped down by `degrees`,
// held upright in front of the player, in device coordinates for a screen
// orientation angle.
function upPushTippedRight(degrees, angle) {
  const lean = degrees * Math.PI / 180;
  // In screen terms: up is -y on screen; tipping right moves it toward screen left (-x).
  const screenX = -Math.sin(lean) * G;
  const screenUp = Math.cos(lean) * G;
  // Screen right and screen up axes in device coordinates.
  const right = screenRightAxis(angle);
  const up = { x: -right.y, y: right.x };
  return { x: screenX * right.x + screenUp * up.x, y: screenX * right.y + screenUp * up.y, z: 0 };
}

function motionEvent(gravity) {
  return new DeviceMotionEvent("devicemotion", { accelerationIncludingGravity: gravity });
}

function fakePermissionClass(answer, log) {
  return { requestPermission: () => { log.push(answer); return answer instanceof Error ? Promise.reject(answer) : Promise.resolve(answer); } };
}

function setUp({ motionAnswer = "granted", orientationAnswer = "granted", angle = 0 } = {}) {
  const target = new EventTarget();
  const orientationTarget = new EventTarget();
  const listOfAsks = [];
  const listOfMessages = [];
  const state = { angle, hasStarted: false };
  const input = new ActionInput({ manifest: MANIFEST });
  const tilt = input.addDevice(new TiltDevice({
    target, orientationTarget, screenAngle: () => state.angle, firstEventWaitMs: 150,
    motionEvents: fakePermissionClass(motionAnswer, listOfAsks),
    orientationEvents: fakePermissionClass(orientationAnswer, listOfAsks),
    onFallback: (message) => listOfMessages.push(message),
    onStarted: () => { state.hasStarted = true; },
  }));
  return { input, tilt, target, orientationTarget, listOfAsks, listOfMessages, state };
}

describe("tilt", () => {
  it("picks the screen's right axis from the orientation angle", () => {
    expect(screenRightAxis(0)).toEqual({ x: 1, y: 0 });
    expect(screenRightAxis(90)).toEqual({ x: 0, y: -1 });
    expect(screenRightAxis(180)).toEqual({ x: -1, y: 0 });
    expect(screenRightAxis(270)).toEqual({ x: 0, y: 1 });
    expect(screenRightAxis(-90)).toEqual({ x: 0, y: 1 });
  });

  it("projects tipping right as a positive lean in portrait", () => {
    expect(leanAcrossScreen(upPushTippedRight(0, 0), 0)).toBeCloseTo(0);
    expect(leanAcrossScreen(upPushTippedRight(30, 0), 0)).toBeCloseTo(0.5);
    expect(leanAcrossScreen(upPushTippedRight(-30, 0), 0)).toBeCloseTo(-0.5);
  });

  it("projects a phone held sideways like a wheel in both landscape directions", () => {
    for (const angle of [90, 270]) {
      expect(leanAcrossScreen(upPushTippedRight(0, angle), angle)).toBeCloseTo(0);
      expect(leanAcrossScreen(upPushTippedRight(20, angle), angle)).toBeCloseTo(Math.sin(20 * Math.PI / 180));
      expect(leanAcrossScreen(upPushTippedRight(-20, angle), angle)).toBeCloseTo(-Math.sin(20 * Math.PI / 180));
    }
    // Landscape counterclockwise: the device's +x points up, its +y points left.
    expect(leanAcrossScreen({ x: G, y: 0, z: 0 }, 90)).toBeCloseTo(0);
    expect(leanAcrossScreen({ x: G * Math.cos(0.3), y: G * Math.sin(0.3), z: 0 }, 90)).toBeCloseTo(Math.sin(0.3));
  });

  it("reads the same lean from orientation angles as from gravity", () => {
    // Portrait, held upright (beta 90), then gamma tips the right side down.
    const flat = gravityFromOrientation(0, 0);
    expect(flat.z).toBeCloseTo(1);
    const tipped = gravityFromOrientation(30, 25);
    expect(leanAcrossScreen(tipped, 0)).toBeCloseTo(Math.cos(30 * Math.PI / 180) * Math.sin(25 * Math.PI / 180));
  });

  it("keeps small wobbles in the dead zone and reaches full lock", () => {
    expect(steerFromLean(0.2 + DEAD_ZONE / 2, 0.2)).toBe(0);
    expect(steerFromLean(0.2 + 0.5, 0.2)).toBeCloseTo(1);
    expect(steerFromLean(-0.9, 0)).toBe(-1);
    expect(steerFromLean(0.28, 0)).toBeCloseTo((0.28 - DEAD_ZONE) / (0.5 - DEAD_ZONE));
  });

  it("asks both permissions inside the tap, before awaiting either", async () => {
    const { tilt, listOfAsks } = setUp();
    const answer = tilt.requestTilt();
    expect(listOfAsks).toEqual(["granted", "granted"]);
    tilt.stop();
    await answer;
  });

  it("steers once granted and events arrive, calibrated to the starting position", async () => {
    const { input, tilt, target, state } = setUp();
    const answer = tilt.requestTilt();
    await wait(10);
    target.dispatchEvent(motionEvent(upPushTippedRight(10, 0))); // the player's straight ahead
    expect(await answer).toBe("tilt");
    expect(state.hasStarted).toBeTruthy();
    expect(input.poll().values.steer).toBe(0);
    target.dispatchEvent(motionEvent(upPushTippedRight(40, 0)));
    const steer = input.poll().values.steer;
    expect(steer).toBeGreaterThan(0.9);
    expect(input.poll().deviceByAction.steer).toBe("tilt");
    tilt.stop();
  });

  it("recalibrates after the phone turns sideways", async () => {
    const { input, tilt, target, orientationTarget, state } = setUp();
    const answer = tilt.requestTilt();
    await wait(10);
    target.dispatchEvent(motionEvent(upPushTippedRight(0, 0)));
    await answer;
    state.angle = 90;
    orientationTarget.dispatchEvent(new Event("change"));
    target.dispatchEvent(motionEvent(upPushTippedRight(5, 90)));
    expect(input.poll().values.steer).toBe(0);
    target.dispatchEvent(motionEvent(upPushTippedRight(25, 90)));
    expect(input.poll().values.steer).toBeGreaterThan(0.5);
    target.dispatchEvent(motionEvent(upPushTippedRight(-15, 90)));
    expect(input.poll().values.steer).toBeLessThan(-0.5);
    tilt.stop();
  });

  it("falls back to the stick when permission is refused, saying so once", async () => {
    const { input, tilt, target, listOfMessages } = setUp({ orientationAnswer: "denied" });
    expect(await tilt.requestTilt()).toBe("stick");
    expect(tilt.fallbackReason).toBe("denied");
    target.dispatchEvent(motionEvent(upPushTippedRight(40, 0)));
    expect(input.poll().values.steer).toBe(0);
    expect(await tilt.requestTilt()).toBe("stick");
    expect(listOfMessages).toEqual([STICK_FALLBACK_MESSAGE, null]);
    expect(STICK_FALLBACK_MESSAGE).toBe("Steering with the stick");
  });

  it("falls back when a permission request throws", async () => {
    const { tilt } = setUp({ motionAnswer: new Error("not allowed") });
    expect(await tilt.requestTilt()).toBe("stick");
    expect(tilt.fallbackReason).toBe("permission_error");
  });

  it("falls back when no event arrives within the wait", async () => {
    const { tilt, listOfMessages } = setUp();
    expect(await tilt.requestTilt()).toBe("stick");
    expect(tilt.fallbackReason).toBe("silent");
    expect(listOfMessages).toEqual([STICK_FALLBACK_MESSAGE]);
  });

  it("turns on where requestPermission does not exist", async () => {
    const target = new EventTarget();
    const input = new ActionInput({ manifest: MANIFEST });
    const tilt = input.addDevice(new TiltDevice({ target, orientationTarget: null, screenAngle: () => 0, motionEvents: {}, orientationEvents: {}, firstEventWaitMs: 150 }));
    const answer = tilt.requestTilt();
    await wait(10);
    target.dispatchEvent(new DeviceOrientationEvent("deviceorientation", { beta: 60, gamma: 0 }));
    expect(await answer).toBe("tilt");
    target.dispatchEvent(new DeviceOrientationEvent("deviceorientation", { beta: 60, gamma: 40 }));
    expect(input.poll().values.steer).toBeGreaterThan(0.3);
    tilt.stop();
  });
});

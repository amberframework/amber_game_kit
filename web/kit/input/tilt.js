// Steering by tilting the phone (design 5, 5.1, 5.2). Reports the `steer`
// axis1 as device "tilt".
//
// The gravity vector comes from DeviceMotionEvent.accelerationIncludingGravity
// (the push that holds the phone up, so +y along the screen's top when the
// phone stands upright), or, when a phone sends no motion, from
// DeviceOrientationEvent beta and gamma. It is projected on the screen's
// horizontal axis, chosen from screen.orientation.angle, so a phone in
// portrait and one held sideways like a wheel both steer: tipping the right
// side down steers right.
//
// Calibration: the first reading after start, and after every orientation
// change, is the straight-ahead position. A dead zone keeps small wobbles
// still; FULL_LOCK_SINE of tilt (about 30 degrees) is full lock.
//
// Permission: requestTilt() must run inside the "Tap to steer by tilting"
// button's own tap handler. It calls DeviceMotionEvent.requestPermission()
// and DeviceOrientationEvent.requestPermission() (where they exist) before
// awaiting either, and tilt starts only when both answer "granted" and an
// event arrives within FIRST_EVENT_WAIT_MS. Otherwise the page keeps (or
// shows) the stick and says STICK_FALLBACK_MESSAGE once.

export const DEAD_ZONE = 0.06;
export const FULL_LOCK_SINE = 0.5;
export const FIRST_EVENT_WAIT_MS = 1000;
export const STICK_FALLBACK_MESSAGE = "Steering with the stick";

// The screen's +x (right) axis in device coordinates for a screen
// orientation angle (0, 90, 180, 270; 90 is the phone turned counterclockwise).
export function screenRightAxis(angleDegrees) {
  const radians = (((angleDegrees % 360) + 360) % 360) * Math.PI / 180;
  // Rounded so the four screen angles give exact axes; + 0 turns -0 into 0.
  return { x: Math.round(Math.cos(radians) * 1e6) / 1e6 + 0, y: Math.round(-Math.sin(radians) * 1e6) / 1e6 + 0 };
}

// The up-push vector in device coordinates from orientation angles (degrees),
// matching accelerationIncludingGravity's direction.
export function gravityFromOrientation(betaDegrees, gammaDegrees) {
  const beta = betaDegrees * Math.PI / 180;
  const gamma = gammaDegrees * Math.PI / 180;
  return { x: -Math.cos(beta) * Math.sin(gamma), y: Math.sin(beta), z: Math.cos(beta) * Math.cos(gamma) };
}

// How far the right side is tipped down, as the sine of the lean: -1..1.
export function leanAcrossScreen(gravity, angleDegrees) {
  const length = Math.hypot(gravity.x, gravity.y, gravity.z);
  if (!(length > 0)) return 0;
  const axis = screenRightAxis(angleDegrees);
  return -(gravity.x * axis.x + gravity.y * axis.y) / length;
}

// Lean relative to the calibrated straight-ahead lean -> steer, -1..1.
export function steerFromLean(lean, neutralLean) {
  const offset = lean - neutralLean;
  if (Math.abs(offset) < DEAD_ZONE) return 0;
  const sign = Math.sign(offset);
  return sign * Math.min(1, (Math.abs(offset) - DEAD_ZONE) / (FULL_LOCK_SINE - DEAD_ZONE));
}

export function currentScreenAngle() {
  if (typeof screen !== "undefined" && screen.orientation && typeof screen.orientation.angle === "number") return screen.orientation.angle;
  if (typeof window.orientation === "number") return window.orientation;
  return 0;
}

export class TiltDevice {
  // target: where device events arrive (window); screenAngle(): the screen
  // orientation angle; motionEvents / orientationEvents: the event classes
  // (DeviceMotionEvent, DeviceOrientationEvent), stubbed in specs;
  // onFallback(message): show the stick and the message; onStarted(): hide the stick.
  constructor({ action = "steer", target = window, screenAngle = currentScreenAngle,
    motionEvents = window.DeviceMotionEvent, orientationEvents = window.DeviceOrientationEvent,
    orientationTarget = (typeof screen !== "undefined" && screen.orientation) || null,
    onFallback = () => {}, onStarted = () => {}, firstEventWaitMs = FIRST_EVENT_WAIT_MS }) {
    this.action = action;
    this.target = target;
    this.screenAngle = screenAngle;
    this.motionEvents = motionEvents;
    this.orientationEvents = orientationEvents;
    this.orientationTarget = orientationTarget;
    this.onFallback = onFallback;
    this.onStarted = onStarted;
    this.firstEventWaitMs = firstEventWaitMs;
    this.state = "off"; // off | asking | waiting | on | fallback
    this.neutralLean = null;
    this.hasShownFallback = false;
    this.hasMotion = false;
    this.input = null;
    this.listeners = [];
  }

  attach(input) { this.input = input; }

  // Call from the tilt button's tap handler. Answers "tilt" or "stick".
  requestTilt() {
    this.state = "asking";
    // Both asks start inside the tap, before any await, so both carry the gesture.
    // Where requestPermission is absent (most of Chrome), the answer is "granted"
    // and only the arrival of events decides.
    const ask = (eventClass) => (eventClass && typeof eventClass.requestPermission === "function"
      ? eventClass.requestPermission() : Promise.resolve("granted"));
    let motionAsk;
    let orientationAsk;
    try {
      motionAsk = ask(this.motionEvents);
      orientationAsk = ask(this.orientationEvents);
    } catch (error) {
      return Promise.resolve(this.fallBack("permission_error"));
    }
    return Promise.all([motionAsk, orientationAsk]).then(
      ([motionAnswer, orientationAnswer]) => {
        if (this.state !== "asking") return "off"; // stopped while the prompt was up
        if (motionAnswer !== "granted" || orientationAnswer !== "granted") return this.fallBack("denied");
        return this.listenAndWait();
      },
      () => this.fallBack("permission_error"),
    );
  }

  listenAndWait() {
    this.state = "waiting";
    this.stopListening();
    return new Promise((resolve) => {
      let isSettled = false;
      const settle = (answer) => { if (!isSettled) { isSettled = true; clearTimeout(timer); resolve(answer); } };
      this.settleWaiting = settle;
      this.firstEventArrived = () => {
        if (this.state !== "waiting") return;
        this.state = "on";
        this.onStarted();
        settle("tilt");
      };
      const timer = setTimeout(() => { if (this.state === "waiting") settle(this.fallBack("silent")); }, this.firstEventWaitMs);
      this.listen("devicemotion", (event) => this.motion(event));
      this.listen("deviceorientation", (event) => this.orientation(event));
      if (this.orientationTarget) this.listen("change", () => this.recalibrate(), this.orientationTarget);
      this.listen("orientationchange", () => this.recalibrate());
    });
  }

  listen(type, handler, target = this.target) {
    target.addEventListener(type, handler);
    this.listeners.push([target, type, handler]);
  }

  stopListening() {
    for (const [target, type, handler] of this.listeners) target.removeEventListener(type, handler);
    this.listeners = [];
  }

  fallBack(reason) {
    this.stopListening();
    this.state = "fallback";
    this.fallbackReason = reason;
    if (this.input) this.input.setAxis("tilt", this.action, 0);
    this.onFallback(this.hasShownFallback ? null : STICK_FALLBACK_MESSAGE);
    this.hasShownFallback = true;
    return "stick";
  }

  // Turns tilt off; a requestTilt() still waiting for its first event answers "off".
  stop() {
    this.stopListening();
    const wasWaiting = this.state === "waiting";
    this.state = "off";
    if (wasWaiting && this.settleWaiting) this.settleWaiting("off");
    if (this.input) this.input.setAxis("tilt", this.action, 0);
  }

  recalibrate() { this.neutralLean = null; }

  motion(event) {
    const gravity = event.accelerationIncludingGravity;
    if (!gravity || gravity.x === null || gravity.x === undefined) return;
    this.hasMotion = true;
    this.reading({ x: gravity.x, y: gravity.y, z: gravity.z ?? 0 });
  }

  orientation(event) {
    if (this.hasMotion || event.beta === null || event.beta === undefined) return;
    this.reading(gravityFromOrientation(event.beta, event.gamma ?? 0));
  }

  reading(gravity) {
    if (this.state === "waiting") this.firstEventArrived();
    if (this.state !== "on") return;
    const lean = leanAcrossScreen(gravity, this.screenAngle());
    if (this.neutralLean === null) this.neutralLean = lean;
    this.steer = steerFromLean(lean, this.neutralLean);
    if (this.input) this.input.setAxis("tilt", this.action, this.steer);
  }
}

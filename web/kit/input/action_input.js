// One ActionInput per page: it reads the game's action manifest (design 4.3)
// and merges every device (keyboard, pointer and touch, thumb stick, gamepad,
// tilt) into one value per action each frame.
//
// Devices report into ActionInput:
//   setAxis(device, action, value)   axis2 {x, y} (screen terms, +x right, +y down) or axis1 number
//   press(device, action) / release(device, action)   buttons
//   tap(device, action, point)       tap_target, a point in world (or page) terms
// Devices that are read once per frame (the gamepad) implement poll(actionInput).
//
// Merging: an axis takes the value of the device pushed furthest from rest,
// so a keyboard and a stick never add up to double speed; a button is held
// while any device holds it, and a press between two frames is never lost;
// taps queue until the next poll.
//
// The probe: the first input that moves an action off rest (a key down, a
// press, a tap, a stick or tilt leaving its dead zone) calls
// probe.inputArrived(kind, device). The game calls frameDrawn() after the draw
// that used the values poll() returned, which answers probe.responded(id).

export const AXIS_REST = 0.0001;

function magnitude(kind, value) {
  if (kind === "axis2") return Math.hypot(value.x, value.y);
  if (kind === "axis1") return Math.abs(value);
  return 0;
}

function restValue(kind) {
  if (kind === "axis2") return { x: 0, y: 0 };
  if (kind === "axis1") return 0;
  if (kind === "button") return { isHeld: false, wasPressed: false };
  return [];
}

export class ActionInput {
  // manifest: [{ name, kind }] (Rules#actionManifest); probe: a PerformanceProbe or null;
  // isBlocked(): true while a menu or dialog owns the input.
  constructor({ manifest, probe = null, isBlocked = () => false }) {
    this.listOfActions = manifest.map((action) => ({ name: action.name, kind: action.kind }));
    this.kindByName = new Map(this.listOfActions.map((action) => [action.name, action.kind]));
    this.probe = probe;
    this.isBlocked = isBlocked;
    this.listOfDevices = [];
    this.axisByDevice = new Map(); // device -> Map(action -> value)
    this.heldByDevice = new Map(); // device -> Set(action)
    this.pressCountByAction = new Map();
    this.listOfTapsByAction = new Map();
    this.listOfPendingInputIds = [];
    this.listOfInputIdsToAnswer = [];
    this.latest = this.restFrame();
  }

  kindOf(action) { return this.kindByName.get(action); }

  hasAction(action) { return this.kindByName.has(action); }

  addDevice(device) {
    this.listOfDevices.push(device);
    if (device.attach) device.attach(this);
    return device;
  }

  noteInput(action, device) {
    if (!this.probe) return;
    this.listOfPendingInputIds.push(this.probe.inputArrived(this.kindOf(action), device));
  }

  setAxis(device, action, value) {
    const kind = this.kindOf(action);
    if (kind !== "axis2" && kind !== "axis1") return;
    if (!this.axisByDevice.has(device)) this.axisByDevice.set(device, new Map());
    const axes = this.axisByDevice.get(device);
    const previous = axes.get(action) ?? restValue(kind);
    axes.set(action, kind === "axis2" ? { x: value.x, y: value.y } : value);
    if (this.isBlocked()) return;
    if (magnitude(kind, previous) <= AXIS_REST && magnitude(kind, value) > AXIS_REST) this.noteInput(action, device);
  }

  press(device, action) {
    if (this.kindOf(action) !== "button") return;
    if (!this.heldByDevice.has(device)) this.heldByDevice.set(device, new Set());
    const held = this.heldByDevice.get(device);
    if (held.has(action)) return;
    held.add(action);
    if (this.isBlocked()) return;
    this.pressCountByAction.set(action, (this.pressCountByAction.get(action) || 0) + 1);
    this.noteInput(action, device);
  }

  release(device, action) {
    this.heldByDevice.get(device)?.delete(action);
  }

  // Lets go of everything a device holds (window blur, a pad unplugged).
  releaseAll(device) {
    this.heldByDevice.get(device)?.clear();
    const axes = this.axisByDevice.get(device);
    if (axes) for (const action of axes.keys()) axes.set(action, restValue(this.kindOf(action)));
  }

  tap(device, action, point) {
    if (this.kindOf(action) !== "tap_target" || this.isBlocked()) return;
    if (!this.listOfTapsByAction.has(action)) this.listOfTapsByAction.set(action, []);
    this.listOfTapsByAction.get(action).push({ x: point.x, y: point.y, device });
    this.noteInput(action, device);
  }

  restFrame() {
    const values = {};
    for (const action of this.listOfActions) values[action.name] = restValue(action.kind);
    return { values, deviceByAction: {} };
  }

  // Reads every device and answers { values: { name: value }, deviceByAction }.
  // axis2 -> {x, y}; axis1 -> number; button -> {isHeld, wasPressed}; tap_target -> [{x, y, device}].
  poll() {
    for (const device of this.listOfDevices) if (device.poll) device.poll(this);
    if (this.isBlocked()) {
      this.pressCountByAction.clear();
      this.listOfTapsByAction.clear();
      this.listOfPendingInputIds = [];
      this.latest = this.restFrame();
      return this.latest;
    }
    const frame = this.restFrame();
    for (const action of this.listOfActions) {
      const { name, kind } = action;
      if (kind === "axis2" || kind === "axis1") {
        let best = restValue(kind);
        let bestDevice = null;
        for (const [device, axes] of this.axisByDevice) {
          const value = axes.get(name);
          if (value !== undefined && magnitude(kind, value) > magnitude(kind, best)) { best = value; bestDevice = device; }
        }
        if (kind === "axis2") {
          const length = Math.hypot(best.x, best.y);
          frame.values[name] = length > 1 ? { x: best.x / length, y: best.y / length } : { x: best.x, y: best.y };
        } else {
          frame.values[name] = Math.max(-1, Math.min(1, best));
        }
        if (bestDevice) frame.deviceByAction[name] = bestDevice;
      } else if (kind === "button") {
        let isHeld = false;
        for (const [device, held] of this.heldByDevice) {
          if (held.has(name)) { isHeld = true; frame.deviceByAction[name] = device; }
        }
        frame.values[name] = { isHeld, wasPressed: (this.pressCountByAction.get(name) || 0) > 0 };
      } else {
        frame.values[name] = this.listOfTapsByAction.get(name) || [];
      }
    }
    this.pressCountByAction.clear();
    this.listOfTapsByAction.clear();
    this.listOfInputIdsToAnswer.push(...this.listOfPendingInputIds);
    this.listOfPendingInputIds = [];
    this.latest = frame;
    return frame;
  }

  value(action) { return this.latest.values[action]; }

  // Call after drawing the frame that used the last poll(): the inputs it
  // carried have now been answered on screen.
  frameDrawn() {
    if (this.probe) for (const inputId of this.listOfInputIdsToAnswer) this.probe.responded(inputId);
    this.listOfInputIdsToAnswer = [];
  }
}

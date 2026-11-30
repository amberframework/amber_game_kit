// Keys to actions (design 5.2, laptop column). Lifted from the shared input.js
// (identical in Woodshop, Quest and Saga), generalized from one direction and
// one action button to the game's action manifest.
//
// Bindings map a KeyboardEvent.code to a list of { action, value }:
//   axis2: value [x, y], the key's push in screen terms; held keys add up and
//          the sum is cut to unit length
//   axis1: value a number; held keys add up, clamped to -1..1
//   button: value true
// A game overrides any part with web/game_config.js `keyboardBindings`, which
// replace the defaults code by code.

const ARROWS_AND_WASD = {
  ArrowRight: [1, 0], KeyD: [1, 0],
  ArrowLeft: [-1, 0], KeyA: [-1, 0],
  ArrowUp: [0, -1], KeyW: [0, -1],
  ArrowDown: [0, 1], KeyS: [0, 1],
};

export function defaultKeyboardBindings(manifest, overrides = {}) {
  const bindings = {};
  const bind = (code, action, value) => { (bindings[code] ||= []).push({ action, value }); };
  const listOfButtons = manifest.filter((action) => action.kind === "button");
  for (const { name, kind } of manifest) {
    if (kind === "axis2") {
      for (const [code, vector] of Object.entries(ARROWS_AND_WASD)) bind(code, name, vector);
    } else if (kind === "axis1" && name === "throttle") {
      bind("ArrowUp", name, 1);
      bind("KeyW", name, 1);
    } else if (kind === "axis1") {
      bind("ArrowLeft", name, -1); bind("KeyA", name, -1);
      bind("ArrowRight", name, 1); bind("KeyD", name, 1);
    }
  }
  const primary = listOfButtons.find((action) => action.name !== "menu");
  if (primary) { bind("Space", primary.name, true); bind("Enter", primary.name, true); }
  if (listOfButtons.some((action) => action.name === "menu")) bind("Escape", "menu", true);
  return { ...bindings, ...overrides };
}

export class KeyboardDevice {
  // target: where key events arrive (window).
  constructor({ bindings, target = window }) {
    this.bindings = bindings;
    this.target = target;
    this.heldCodes = new Set();
    this.input = null;
  }

  attach(input) {
    this.input = input;
    this.target.addEventListener("keydown", (event) => this.keyDown(event));
    this.target.addEventListener("keyup", (event) => this.keyUp(event));
    this.target.addEventListener("blur", () => { this.heldCodes.clear(); input.releaseAll("keyboard"); });
  }

  keyDown(event) {
    const listOfBindings = this.bindings[event.code];
    if (!listOfBindings) return;
    if (!this.input.isBlocked()) event.preventDefault?.();
    if (event.repeat && this.heldCodes.has(event.code)) return;
    this.heldCodes.add(event.code);
    this.update(listOfBindings, true);
  }

  keyUp(event) {
    const listOfBindings = this.bindings[event.code];
    if (!listOfBindings) return;
    this.heldCodes.delete(event.code);
    this.update(listOfBindings, false);
  }

  update(listOfBindings, isDown) {
    for (const { action } of listOfBindings) {
      const kind = this.input.kindOf(action);
      if (kind === "button") {
        if (isDown) this.input.press("keyboard", action);
        else if (!this.isActionHeld(action)) this.input.release("keyboard", action);
      } else if (kind === "axis2" || kind === "axis1") {
        this.input.setAxis("keyboard", action, this.axisValue(action, kind));
      }
    }
  }

  isActionHeld(action) {
    for (const code of this.heldCodes) {
      if ((this.bindings[code] || []).some((binding) => binding.action === action)) return true;
    }
    return false;
  }

  axisValue(action, kind) {
    let x = 0;
    let y = 0;
    let sum = 0;
    for (const code of this.heldCodes) {
      for (const binding of this.bindings[code] || []) {
        if (binding.action !== action) continue;
        if (kind === "axis2") { x += binding.value[0]; y += binding.value[1]; } else sum += binding.value;
      }
    }
    if (kind === "axis1") return Math.max(-1, Math.min(1, sum));
    const length = Math.hypot(x, y);
    return length === 0 ? { x: 0, y: 0 } : { x: x / length, y: y / length };
  }
}

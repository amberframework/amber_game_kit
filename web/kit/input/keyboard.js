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
// replace the defaults code by code, or passes its shared bindings file
// (config/bindings.json, the same file the Mac build reads), which replaces
// the keys of each action it names and leaves every other action on its
// defaults:
//   { "actions": { "steer": { "negative": ["ArrowLeft"], "positive": ["ArrowRight"] },
//                  "move": { "left": [...], "right": [...], "up": [...], "down": [...] },
//                  "honk": { "keys": ["Space", "Enter"] } } }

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
  if (overrides && typeof overrides.actions === "object" && overrides.actions !== null) {
    return withSharedBindings(bindings, manifest, overrides.actions);
  }
  return { ...bindings, ...overrides };
}

// The value each direction of a shared bindings file pushes, by action kind.
const DIRECTION_VALUES = {
  axis1: { negative: -1, positive: 1 },
  axis2: { left: [-1, 0], right: [1, 0], up: [0, -1], down: [0, 1] },
  button: { keys: true },
};

// The defaults with each action the shared file names given its keys instead.
// A direction the action's kind does not have, or an action the game does not
// declare, throws with its name, as the Mac build stops on an unknown key.
export function withSharedBindings(defaults, manifest, actions) {
  const kindByAction = Object.fromEntries(manifest.map(({ name, kind }) => [name, kind]));
  const bindings = {};
  for (const [code, listOfBindings] of Object.entries(defaults)) {
    const kept = listOfBindings.filter(({ action }) => !(action in actions));
    if (kept.length) bindings[code] = kept;
  }
  for (const [action, byDirection] of Object.entries(actions)) {
    const kind = kindByAction[action];
    if (!kind) throw new Error(`bindings name the action ${action}, which the game does not declare`);
    for (const [direction, listOfCodes] of Object.entries(byDirection)) {
      const values = DIRECTION_VALUES[kind] || {};
      if (!(direction in values)) throw new Error(`bindings give ${action} (${kind}) the direction ${direction}`);
      for (const code of listOfCodes) (bindings[code] ||= []).push({ action, value: values[direction] });
    }
  }
  return bindings;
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

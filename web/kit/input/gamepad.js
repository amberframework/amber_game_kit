// Physical game pads through the Gamepad API, read once per frame from
// ActionInput.poll() (design 5.2, gamepad column). Pads use the `standard`
// mapping: axes 0/1 left stick, buttons 12-15 the d-pad, 0 the south face
// button (A / Cross), 7 the right trigger, 9 start. Reports as device "gamepad".
//
// A pad appears only after a button press while the page is visible; the
// shared screen listens with listenForGamepads() and offers "Press A to join".

export const STICK_DEAD_ZONE = 0.15;
export const BUTTON_SOUTH = 0;
export const BUTTON_RIGHT_TRIGGER = 7;
export const BUTTON_START = 9;
export const BUTTON_DPAD_UP = 12;
export const BUTTON_DPAD_DOWN = 13;
export const BUTTON_DPAD_LEFT = 14;
export const BUTTON_DPAD_RIGHT = 15;

// Bindings: { action: { source } } where source is one of
//   { stick: "left" }                axis2 from the left stick plus the d-pad
//   { stickX: "left" }               axis1 from the left stick's x
//   { button: n, analog: true }      axis1 from a button's analog value (triggers)
//   { button: n }                    a button
export function defaultGamepadBindings(manifest, overrides = {}) {
  const bindings = {};
  const listOfButtons = manifest.filter((action) => action.kind === "button");
  for (const { name, kind } of manifest) {
    if (kind === "axis2") bindings[name] = { stick: "left" };
    else if (kind === "axis1" && name === "throttle") bindings[name] = { button: BUTTON_RIGHT_TRIGGER, analog: true };
    else if (kind === "axis1") bindings[name] = { stickX: "left" };
  }
  const primary = listOfButtons.find((action) => action.name !== "menu");
  if (primary) bindings[primary.name] = { button: BUTTON_SOUTH };
  if (listOfButtons.some((action) => action.name === "menu")) bindings.menu = { button: BUTTON_START };
  return { ...bindings, ...overrides };
}

function isButtonDown(pad, index) {
  const button = pad.buttons[index];
  return Boolean(button && (button.pressed || button.value > 0.5));
}

function deadZoned(x, y) {
  const length = Math.hypot(x, y);
  if (length < STICK_DEAD_ZONE) return { x: 0, y: 0 };
  const scaled = Math.min(1, (length - STICK_DEAD_ZONE) / (1 - STICK_DEAD_ZONE));
  return { x: (x / length) * scaled, y: (y / length) * scaled };
}

export class GamepadDevice {
  // getGamepads: () => navigator.getGamepads() (a stub in specs); padIndex: which pad, or null for the first connected.
  constructor({ bindings, getGamepads = () => (navigator.getGamepads ? navigator.getGamepads() : []), padIndex = null }) {
    this.bindings = bindings;
    this.getGamepads = getGamepads;
    this.padIndex = padIndex;
  }

  currentPad() {
    const list = Array.from(this.getGamepads() || []);
    if (this.padIndex !== null) return list[this.padIndex] || null;
    return list.find((pad) => pad && pad.connected !== false) || null;
  }

  poll(input) {
    const pad = this.currentPad();
    if (!pad) { input.releaseAll("gamepad"); return; }
    for (const [action, source] of Object.entries(this.bindings)) {
      const kind = input.kindOf(action);
      if (!kind) continue;
      if (kind === "button") {
        if (isButtonDown(pad, source.button)) input.press("gamepad", action);
        else input.release("gamepad", action);
      } else if (kind === "axis2" && source.stick) {
        let { x, y } = deadZoned(pad.axes[0] || 0, pad.axes[1] || 0);
        const padX = (isButtonDown(pad, BUTTON_DPAD_RIGHT) ? 1 : 0) - (isButtonDown(pad, BUTTON_DPAD_LEFT) ? 1 : 0);
        const padY = (isButtonDown(pad, BUTTON_DPAD_DOWN) ? 1 : 0) - (isButtonDown(pad, BUTTON_DPAD_UP) ? 1 : 0);
        if (padX !== 0 || padY !== 0) {
          const length = Math.hypot(padX, padY);
          x = padX / length;
          y = padY / length;
        }
        input.setAxis("gamepad", action, { x, y });
      } else if (kind === "axis1") {
        let value = 0;
        if (source.stickX) value = deadZoned(pad.axes[0] || 0, 0).x;
        else if (source.analog) value = pad.buttons[source.button]?.value || 0;
        else if (source.button !== undefined) value = isButtonDown(pad, source.button) ? 1 : 0;
        input.setAxis("gamepad", action, value);
      }
    }
  }
}

// Calls onConnected(gamepad) when a pad appears (the shared screen's "Press A to join").
export function listenForGamepads(onConnected, target = window) {
  const handler = (event) => onConnected(event.gamepad);
  target.addEventListener("gamepadconnected", handler);
  return () => target.removeEventListener("gamepadconnected", handler);
}

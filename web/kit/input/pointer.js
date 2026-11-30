// Touch and mouse through Pointer Events (design 5.2, phone and laptop
// columns): a tap on the play field is a tap_target, a drag steers the axis2
// action, the big action button presses a button, and a held pedal drives
// `throttle`. Lifted from the shared input.js (identical in Woodshop, Quest
// and Saga).
//
// A drag steers toward the finger: from the player's feet when the game gives
// playerFeet() (the shared input.js behavior), else from where the drag
// started, reaching full length DRAG_FULL_CSS away.
//
// Each input reports as device "touch" for a finger and "pointer" for a mouse or pen.

// Keeps a finger's moves on the control that took it. A pointer the browser
// no longer tracks makes setPointerCapture throw; the control still works without it.
function capturePointer(element, pointerId) {
  try { element.setPointerCapture?.(pointerId); } catch { /* pointer already gone */ }
}

export const DRAG_START_CSS = 14;
export const DRAG_FULL_CSS = 60;
const FEET_REST_WORLD = 4;

function deviceOf(event) {
  return event.pointerType === "touch" ? "touch" : "pointer";
}

export class PointerDevice {
  // canvas: the play field; renderer: anything with pageToWorld(pageX, pageY) (renderer_helpers.js FollowCamera);
  // moveAction / tapAction: action names (default the manifest's first axis2 / tap_target);
  // actionButton + buttonAction, pedal + pedalAction: optional on-screen controls.
  constructor({ canvas, renderer = null, playerFeet = null, moveAction = null, tapAction = null,
    actionButton = null, buttonAction = null, pedal = null, pedalAction = "throttle" }) {
    this.canvas = canvas;
    this.renderer = renderer;
    this.playerFeet = playerFeet;
    this.moveAction = moveAction;
    this.tapAction = tapAction;
    this.actionButton = actionButton;
    this.buttonAction = buttonAction;
    this.pedal = pedal;
    this.pedalAction = pedalAction;
    this.pointer = null;
    this.input = null;
  }

  attach(input) {
    this.input = input;
    const manifest = input.listOfActions;
    this.moveAction ||= manifest.find((action) => action.kind === "axis2")?.name || null;
    this.tapAction ||= manifest.find((action) => action.kind === "tap_target")?.name || null;
    this.buttonAction ||= manifest.find((action) => action.kind === "button" && action.name !== "menu")?.name || null;
    const canvas = this.canvas;

    canvas.addEventListener("pointerdown", (event) => {
      if (input.isBlocked()) return;
      event.preventDefault();
      capturePointer(canvas, event.pointerId);
      this.pointer = { id: event.pointerId, device: deviceOf(event), startX: event.clientX, startY: event.clientY, x: event.clientX, y: event.clientY, isDragging: false };
    });
    canvas.addEventListener("pointermove", (event) => {
      const p = this.pointer;
      if (!p || p.id !== event.pointerId) return;
      p.x = event.clientX;
      p.y = event.clientY;
      if (!p.isDragging && Math.hypot(p.x - p.startX, p.y - p.startY) > DRAG_START_CSS) p.isDragging = true;
    });
    const letGo = (event) => {
      const p = this.pointer;
      if (!p || p.id !== event.pointerId) return;
      this.pointer = null;
      if (this.moveAction) input.setAxis(p.device, this.moveAction, { x: 0, y: 0 });
      if (!p.isDragging && event.type === "pointerup" && this.tapAction) {
        const point = this.renderer ? this.renderer.pageToWorld(event.clientX, event.clientY) : { x: event.clientX, y: event.clientY };
        input.tap(p.device, this.tapAction, point);
      }
    };
    canvas.addEventListener("pointerup", letGo);
    canvas.addEventListener("pointercancel", letGo);

    if (this.actionButton && this.buttonAction) this.holdControl(this.actionButton, this.buttonAction, "press");
    if (this.pedal && input.hasAction(this.pedalAction)) this.holdControl(this.pedal, this.pedalAction, "axis");
  }

  // A control held under a finger: a button press, or an axis1 at 1 while held.
  holdControl(element, action, mode) {
    const input = this.input;
    let heldBy = null;
    element.addEventListener("pointerdown", (event) => {
      event.preventDefault();
      capturePointer(element, event.pointerId);
      heldBy = { id: event.pointerId, device: deviceOf(event) };
      if (mode === "press") input.press(heldBy.device, action);
      else input.setAxis(heldBy.device, action, 1);
    });
    const letGo = (event) => {
      if (!heldBy || heldBy.id !== event.pointerId) return;
      if (mode === "press") input.release(heldBy.device, action);
      else input.setAxis(heldBy.device, action, 0);
      heldBy = null;
    };
    element.addEventListener("pointerup", letGo);
    element.addEventListener("pointercancel", letGo);
  }

  // The drag direction is read each frame: the player moves under the finger.
  poll(input) {
    const p = this.pointer;
    if (!p || !p.isDragging || !this.moveAction) return;
    input.setAxis(p.device, this.moveAction, this.dragVector(p));
  }

  dragVector(p) {
    if (this.renderer && this.playerFeet) {
      const target = this.renderer.pageToWorld(p.x, p.y);
      const feet = this.playerFeet();
      const dx = target.x - feet.x;
      const dy = target.y - feet.y;
      const length = Math.hypot(dx, dy);
      return length < FEET_REST_WORLD ? { x: 0, y: 0 } : { x: dx / length, y: dy / length };
    }
    const dx = (p.x - p.startX) / DRAG_FULL_CSS;
    const dy = (p.y - p.startY) / DRAG_FULL_CSS;
    const length = Math.hypot(dx, dy);
    return length > 1 ? { x: dx / length, y: dy / length } : { x: dx, y: dy };
  }
}

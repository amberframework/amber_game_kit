// On-screen thumb stick for touch screens (design 5.2): it drives the game's
// axis2 action when the game asks for a stick, and the `steer` axis1 (its x)
// when tilt is off or refused. Reports as device "stick".
//
// The page supplies two elements: `base` (the round pad, which takes the
// pointer) and an optional `knob` inside it, moved with a transform.

// Keeps a finger's moves on the control that took it. A pointer the browser
// no longer tracks makes setPointerCapture throw; the control still works without it.
function capturePointer(element, pointerId) {
  try { element.setPointerCapture?.(pointerId); } catch { /* pointer already gone */ }
}

export const STICK_DEAD_ZONE = 0.12;

export class ThumbStick {
  // axis2Action: the axis2 action to drive (or null); axis1Action: the axis1
  // action its x drives (or null); radiusCss: how far the knob travels.
  constructor({ base, knob = null, axis2Action = null, axis1Action = null, radiusCss = 48 }) {
    this.base = base;
    this.knob = knob;
    this.axis2Action = axis2Action;
    this.axis1Action = axis1Action;
    this.radiusCss = radiusCss;
    this.heldBy = null;
    this.input = null;
  }

  attach(input) {
    this.input = input;
    const base = this.base;
    base.style.touchAction = "none";
    base.addEventListener("pointerdown", (event) => {
      if (input.isBlocked()) return;
      event.preventDefault();
      capturePointer(base, event.pointerId);
      const box = base.getBoundingClientRect();
      this.heldBy = { id: event.pointerId, centerX: box.left + box.width / 2, centerY: box.top + box.height / 2 };
      this.moveTo(event.clientX, event.clientY);
    });
    base.addEventListener("pointermove", (event) => {
      if (this.heldBy && this.heldBy.id === event.pointerId) this.moveTo(event.clientX, event.clientY);
    });
    const letGo = (event) => {
      if (!this.heldBy || this.heldBy.id !== event.pointerId) return;
      this.heldBy = null;
      this.report(0, 0);
    };
    base.addEventListener("pointerup", letGo);
    base.addEventListener("pointercancel", letGo);
  }

  moveTo(pageX, pageY) {
    let x = (pageX - this.heldBy.centerX) / this.radiusCss;
    let y = (pageY - this.heldBy.centerY) / this.radiusCss;
    const length = Math.hypot(x, y);
    if (length > 1) { x /= length; y /= length; }
    if (length < STICK_DEAD_ZONE) { x = 0; y = 0; }
    this.report(x, y);
  }

  report(x, y) {
    if (this.knob) this.knob.style.transform = `translate(${x * this.radiusCss}px, ${y * this.radiusCss}px)`;
    if (this.axis2Action) this.input.setAxis("stick", this.axis2Action, { x, y });
    if (this.axis1Action) this.input.setAxis("stick", this.axis1Action, x);
  }

  show() { this.base.hidden = false; }

  hide() {
    this.base.hidden = true;
    if (this.input) this.report(0, 0);
  }
}

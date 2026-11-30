// Frame-time, input-to-response and memory samples for the playtest harness.
//
// The report shape is a contract with tooling/budget_check.rb (GK2
// contracts.md, "Performance probe report"); change it only with a new
// kit_probe_version.
//
// The game calls, each frame:
//   probe.frameStarted()            first thing in the requestAnimationFrame callback
//   ...advance the rules, draw...
//   probe.frameEnded()              after the draw
// and, for input:
//   const id = probe.inputArrived(actionKind, device)   when an input event lands
//   probe.responded(id)                                 from the draw step whose picture reflects it
// plus probe.firstPlayable() once, and probe.worldDrawn() after every (re)load
// or reconnect. ActionInput (input/action_input.js) makes the input calls for
// the game; see its frameDrawn().

export const KIT_PROBE_VERSION = 1;
export const LONG_ANIMATION_FRAME_BUDGET_MS = 16.7;
export const LIST_OF_ACTION_KINDS = Object.freeze(["axis2", "axis1", "button", "tap_target"]);
export const LIST_OF_DEVICES = Object.freeze(["keyboard", "touch", "pointer", "tilt", "gamepad", "stick"]);

// Nearest-rank percentile (p in 0..100) of a list of numbers; null when empty.
export function percentile(listOfValues, p) {
  if (!listOfValues.length) return null;
  const sorted = [...listOfValues].sort((a, b) => a - b);
  const rank = Math.max(1, Math.ceil((p / 100) * sorted.length));
  return sorted[Math.min(rank, sorted.length) - 1];
}

export class PerformanceProbe {
  // memoryBytes() answers the WebAssembly memory size; now() is the clock.
  constructor({ memoryBytes = () => 0, now = () => performance.now(), observeLongAnimationFrames = true } = {}) {
    this.memoryBytes = memoryBytes;
    this.now = now;
    this.firstPlayableAtMs = null;
    this.worldDrawnAtMs = null;
    this.observer = null;
    this.reset();
    if (observeLongAnimationFrames) this.observeLongAnimationFrames();
  }

  // Clears the samples and counts; the first-playable and world-drawn times
  // are moments in the page's life, so they stay.
  reset() {
    this.listOfFrameWorkMs = [];
    this.listOfFrameIntervalMs = [];
    this.listOfResponseSamples = [];
    this.longAnimationFrameCount = 0;
    this.longAnimationFrameOverBudgetCount = 0;
    this.frameStartedAt = null;
    this.previousFrameStartedAt = null;
    this.pendingInputById = new Map();
    this.nextInputId = 1;
    this.wasmMemoryPeakBytes = this.readMemoryBytes();
  }

  observeLongAnimationFrames() {
    const supported = typeof PerformanceObserver !== "undefined" &&
      (PerformanceObserver.supportedEntryTypes || []).includes("long-animation-frame");
    if (!supported) return false;
    this.observer = new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) this.countLongAnimationFrame(entry.duration);
    });
    this.observer.observe({ type: "long-animation-frame", buffered: true });
    return true;
  }

  countLongAnimationFrame(durationMs) {
    this.longAnimationFrameCount += 1;
    if (durationMs > LONG_ANIMATION_FRAME_BUDGET_MS) this.longAnimationFrameOverBudgetCount += 1;
  }

  frameStarted() {
    const at = this.now();
    if (this.previousFrameStartedAt !== null) this.listOfFrameIntervalMs.push(at - this.previousFrameStartedAt);
    this.previousFrameStartedAt = at;
    this.frameStartedAt = at;
  }

  frameEnded() {
    if (this.frameStartedAt === null) return;
    this.listOfFrameWorkMs.push(this.now() - this.frameStartedAt);
    this.frameStartedAt = null;
    this.readMemoryBytes();
  }

  inputArrived(actionKind, device) {
    if (!LIST_OF_ACTION_KINDS.includes(actionKind)) throw new TypeError(`unknown action kind ${actionKind}`);
    if (!LIST_OF_DEVICES.includes(device)) throw new TypeError(`unknown input device ${device}`);
    const inputId = this.nextInputId;
    this.nextInputId += 1;
    this.pendingInputById.set(inputId, { actionKind, device, arrivedAt: this.now() });
    return inputId;
  }

  // Only the first answer to an input counts.
  responded(inputId) {
    const pending = this.pendingInputById.get(inputId);
    if (!pending) return false;
    this.pendingInputById.delete(inputId);
    this.listOfResponseSamples.push({ action_kind: pending.actionKind, device: pending.device, response_ms: this.now() - pending.arrivedAt });
    return true;
  }

  firstPlayable() {
    if (this.firstPlayableAtMs === null) this.firstPlayableAtMs = this.now();
  }

  worldDrawn() {
    this.worldDrawnAtMs = this.now();
  }

  readMemoryBytes() {
    const bytes = Number(this.memoryBytes()) || 0;
    if (bytes > (this.wasmMemoryPeakBytes || 0)) this.wasmMemoryPeakBytes = bytes;
    return bytes;
  }

  report() {
    return {
      kit_probe_version: KIT_PROBE_VERSION,
      frame_work_ms: [...this.listOfFrameWorkMs],
      frame_interval_ms: [...this.listOfFrameIntervalMs],
      long_animation_frame_count: this.longAnimationFrameCount,
      long_animation_frame_over_budget_count: this.longAnimationFrameOverBudgetCount,
      list_of_response_samples: this.listOfResponseSamples.map((sample) => ({ ...sample })),
      first_playable_at_ms: this.firstPlayableAtMs,
      world_drawn_at_ms: this.worldDrawnAtMs,
      wasm_memory_bytes: this.readMemoryBytes(),
      wasm_memory_peak_bytes: this.wasmMemoryPeakBytes,
    };
  }
}

// Installs the page's one probe and exposes it to the harness as
// window.amberGameKitProbe. `rules` is the loaded Rules (rules_loader.js) or
// anything with memoryBytes(); it may be null before the rules load.
export function installPerformanceProbe(rules, options = {}) {
  const probe = new PerformanceProbe({ memoryBytes: () => (rules && rules.memoryBytes ? rules.memoryBytes() : 0), ...options });
  window.amberGameKitProbe = probe;
  return probe;
}

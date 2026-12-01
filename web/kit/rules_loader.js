// Loads a game's Crystal rules (a WASI command built for wasm32) and wraps the
// exports AmberGameKit::Bridge.export_rules emits (design 4.1), named
// `<prefix>_<name>`. Lifted from Quest web/js/rules.js.
//
// _start sets up Crystal's runtime and ends with proc_exit; the instance stays
// alive for the exported functions. WASI output goes to the console with a
// "[rules]" prefix, which the soak counts as a failure.

class ProcessExit {
  constructor(code) { this.code = code; }
}

export function wasiShim(memoryRef, log = console) {
  const view = () => new DataView(memoryRef.memory.buffer);
  const decoder = new TextDecoder();
  return {
    args_get: () => 0,
    args_sizes_get: (countPtr, sizePtr) => { view().setUint32(countPtr, 0, true); view().setUint32(sizePtr, 0, true); return 0; },
    environ_get: () => 0,
    environ_sizes_get: (countPtr, sizePtr) => { view().setUint32(countPtr, 0, true); view().setUint32(sizePtr, 0, true); return 0; },
    clock_time_get: (_id, _precision, outPtr) => {
      view().setBigUint64(outPtr, BigInt(Math.round(performance.now() * 1e6)), true);
      return 0;
    },
    fd_close: () => 0,
    fd_fdstat_get: () => 0,
    fd_fdstat_set_flags: () => 0,
    fd_prestat_get: () => 8,
    fd_prestat_dir_name: () => 28,
    fd_seek: () => 0,
    fd_read: () => 0,
    fd_pread: () => 0,
    fd_write: (fd, iovs, count, writtenPtr) => {
      const dv = view();
      let total = 0;
      let text = "";
      for (let i = 0; i < count; i++) {
        const ptr = dv.getUint32(iovs + i * 8, true);
        const len = dv.getUint32(iovs + i * 8 + 4, true);
        text += decoder.decode(new Uint8Array(memoryRef.memory.buffer, ptr, len));
        total += len;
      }
      if (text.trim()) (fd === 2 ? log.warn : log.log).call(log, "[rules]", text.trimEnd());
      dv.setUint32(writtenPtr, total, true);
      return 0;
    },
    path_open: () => 76,
    poll_oneoff: () => 0,
    proc_exit: (code) => { throw new ProcessExit(code); },
    random_get: (ptr, len) => { crypto.getRandomValues(new Uint8Array(memoryRef.memory.buffer, ptr, len)); return 0; },
    sched_yield: () => 0,
  };
}

// Instantiates the rules from wasm bytes; `prefix` is the game's export prefix ("quest").
export async function instantiateRules(bytes, prefix) {
  const memoryRef = { memory: null };
  const imports = { wasi_snapshot_preview1: wasiShim(memoryRef) };
  const { instance } = await WebAssembly.instantiate(bytes, imports);
  const exports = instance.exports;
  memoryRef.memory = exports.memory;
  try {
    exports._start();
  } catch (error) {
    if (!(error instanceof ProcessExit)) throw error;
  }
  return new Rules(exports, prefix);
}

export async function loadRules(url, prefix) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`rules ${url}: HTTP ${response.status}`);
  return instantiateRules(await response.arrayBuffer(), prefix);
}

// The `_load_save` answers.
export const SAVE_LOADED = "loaded";
export const SAVE_REFUSED = "refused";
export const SAVE_NEWER_THAN_THIS_BUILD = "newer_than_this_build";

// The `_adopt_room_world` answers (AmberGameKit::Bridge::AdoptionOutcome).
export const ADOPTION_REFUSED = "refused";
export const ADOPTED_FROM_PARTY_COPY = "from_party_copy";
export const ADOPTED_FROM_ROOM_WORLD_ONLY = "from_room_world_only";

// CopyRelation names as the page uses them.
export const LIST_OF_COPY_RELATIONS = Object.freeze(["same", "ancestor", "descendant", "branch", "different_world"]);

// "Same", "DifferentWorld", "\"Ancestor\"" or {"relation": "Branch"} -> "same", "different_world", ...
export function normalizeCopyRelation(answer) {
  let value = answer;
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (trimmed.startsWith("\"") || trimmed.startsWith("{")) {
      try { value = JSON.parse(trimmed); } catch { value = trimmed; }
    } else {
      value = trimmed;
    }
  }
  if (value && typeof value === "object") {
    if (value.readable === false) throw new Error("the rules could not read one of the two copies");
    value = value.copy_relation ?? value.relation;
  }
  const name = String(value).replace(/([a-z])([A-Z])/g, "$1_$2").toLowerCase();
  if (!LIST_OF_COPY_RELATIONS.includes(name)) throw new Error(`unknown copy relation ${JSON.stringify(answer)}`);
  return name;
}

// The rules' ActionManifest ({"list_of_actions": [{"action_identifier": "move",
// "action_kind": "axis2"}, ...]}) as the page's list of { name, kind }. A plain
// list of { name, kind } (a game_config.js override) passes through.
export function normalizeActionManifest(manifest) {
  const list = Array.isArray(manifest) ? manifest : (manifest && manifest.list_of_actions) || [];
  return list.map((action) => ({ name: String(action.action_identifier ?? action.name), kind: String(action.action_kind ?? action.kind) }));
}

export class Rules {
  constructor(exports, prefix) {
    this.x = exports;
    this.prefix = prefix;
    this.encoder = new TextEncoder();
    this.decoder = new TextDecoder();
  }

  call(name, ...args) {
    const exported = this.x[`${this.prefix}_${name}`];
    if (typeof exported !== "function") throw new Error(`the rules do not export ${this.prefix}_${name}`);
    return exported(...args);
  }

  memoryBytes() { return this.x.memory.buffer.byteLength; }

  writeInput(text) {
    const bytes = this.encoder.encode(text);
    const ptr = this.call("input_buffer");
    new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
    return bytes.length;
  }

  readOutput(ptr) {
    const size = this.call("output_size");
    return this.decoder.decode(new Uint8Array(this.x.memory.buffer, ptr, size).slice());
  }

  worldJson() { return this.readOutput(this.call("world_json")); }
  loadWorld(json) { return this.call("load_world", this.writeInput(json)) === 1; }
  newWorld() { this.call("new_world"); }
  advance(ms) { this.call("advance", ms); }

  apply(action) {
    const length = this.writeInput(JSON.stringify(action));
    return JSON.parse(this.readOutput(this.call("apply", length)));
  }

  // The world wrapped in a SaveEnvelope (design 4.2) for this room code, as an object.
  saveEnvelope(roomCode) { return JSON.parse(this.readOutput(this.call("save_json", this.writeInput(roomCode)))); }

  // Loads an envelope (object or JSON text): SAVE_LOADED, SAVE_REFUSED or SAVE_NEWER_THAN_THIS_BUILD.
  loadSave(envelope) {
    const text = typeof envelope === "string" ? envelope : JSON.stringify(envelope);
    const answer = this.call("load_save", this.writeInput(text));
    if (answer === 1) return SAVE_LOADED;
    if (answer === -1) return SAVE_NEWER_THAN_THIS_BUILD;
    return SAVE_REFUSED;
  }

  // This phone was promoted to host: take over the room's world. worldJson is
  // the relay's latest world (the `role` body), worldIdentifier the room's,
  // partyCopy the last party_copy envelope this phone got (or null). Answers
  // ADOPTED_FROM_PARTY_COPY, ADOPTED_FROM_ROOM_WORLD_ONLY or ADOPTION_REFUSED.
  adoptRoomWorld({ worldIdentifier, worldJson, partyCopy = null }) {
    const text = JSON.stringify({ world_identifier: worldIdentifier, world_json: worldJson, party_copy: partyCopy });
    const answer = this.call("adopt_room_world", this.writeInput(text));
    if (answer === 1) return ADOPTED_FROM_PARTY_COPY;
    if (answer === 2) return ADOPTED_FROM_ROOM_WORLD_ONLY;
    return ADOPTION_REFUSED;
  }

  // StepResult: 8 Float64 slots [x, y, column, row, on_doorway, destination, arrival_x, arrival_y].
  step(placeIndex, feetX, feetY, dx, dy) {
    const ptr = this.call("step", placeIndex, feetX, feetY, dx, dy);
    const r = new Float64Array(this.x.memory.buffer, ptr, 8);
    return { x: r[0], y: r[1], column: r[2], row: r[3], isOnDoorway: r[4] === 1, destination: r[5], arrivalX: r[6], arrivalY: r[7] };
  }

  // The route as a list of world points [{x, y}, ...].
  route(placeIndex, feetX, feetY, column, row) {
    return JSON.parse(this.readOutput(this.call("route", placeIndex, feetX, feetY, column, row)));
  }

  actionManifest() { return normalizeActionManifest(JSON.parse(this.readOutput(this.call("action_manifest")))); }

  // Why the latest refused call was refused, as { exportName, errorClass,
  // message } (message at most 200 bytes), or null when none was or the rules
  // predate the `_last_error` export.
  lastError() {
    if (typeof this.x[`${this.prefix}_last_error`] !== "function") return null;
    const answer = JSON.parse(this.readOutput(this.call("last_error")));
    return answer && { exportName: answer.export_name, errorClass: answer.error_class, message: answer.message };
  }

  // Two envelopes in, one of LIST_OF_COPY_RELATIONS out (how the first
  // relates to the second). The input buffer holds
  // {"first_envelope": ..., "second_envelope": ...}; the answer is
  // {"readable": bool, "copy_relation": "..."}.
  compareCopies(firstEnvelope, secondEnvelope) {
    const length = this.writeInput(JSON.stringify({ first_envelope: firstEnvelope, second_envelope: secondEnvelope }));
    return normalizeCopyRelation(this.readOutput(this.call("compare_copies", length)));
  }

  // A game export made with Bridge.export_json: numeric arguments first, then
  // (when `text` is given) the length of `text` written to the input buffer.
  // Answers parsed JSON.
  extraJson(name, listOfArguments = [], text = null) {
    const args = [...listOfArguments];
    if (text !== null) args.push(this.writeInput(text));
    return JSON.parse(this.readOutput(this.call(name, ...args)));
  }
}

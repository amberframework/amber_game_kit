import { describe, it, expect } from "./support/runner.js";
import { Rules, wasiShim, normalizeCopyRelation, normalizeActionManifest, SAVE_LOADED, SAVE_REFUSED, SAVE_NEWER_THAN_THIS_BUILD,
  ADOPTION_REFUSED, ADOPTED_FROM_PARTY_COPY, ADOPTED_FROM_ROOM_WORLD_ONLY } from "../kit/rules_loader.js";

// Stand-in exports with the shape AmberGameKit::Bridge.export_rules emits:
// one input buffer at INPUT, answers written at OUTPUT.
const INPUT = 1024;
const OUTPUT = 8192;

function fakeExports(prefix, answers) {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const state = { lastInput: null, outputSize: 0 };
  const readInput = (length) => new TextDecoder().decode(new Uint8Array(memory.buffer, INPUT, length));
  const answer = (text) => {
    const bytes = new TextEncoder().encode(text);
    new Uint8Array(memory.buffer, OUTPUT, bytes.length).set(bytes);
    state.outputSize = bytes.length;
    return OUTPUT;
  };
  const exports = { memory };
  exports[`${prefix}_input_buffer`] = () => INPUT;
  exports[`${prefix}_output_size`] = () => state.outputSize;
  exports[`${prefix}_world_json`] = () => answer('{"gold":1}');
  exports[`${prefix}_save_json`] = (length) => { state.lastInput = readInput(length); return answer(JSON.stringify({ room_code: state.lastInput })); };
  exports[`${prefix}_load_save`] = (length) => { state.lastInput = readInput(length); return answers.loadSave; };
  exports[`${prefix}_adopt_room_world`] = (length) => { state.lastInput = readInput(length); return answers.adopt; };
  exports[`${prefix}_compare_copies`] = (length) => { state.lastInput = readInput(length); return answer(answers.compare); };
  exports[`${prefix}_action_manifest`] = () => answer(answers.manifest);
  if (answers.lastError !== undefined) exports[`${prefix}_last_error`] = () => answer(answers.lastError);
  exports[`${prefix}_prompt`] = (place, x, y, length) => { state.lastInput = readInput(length); return answer(JSON.stringify({ place, x, y })); };
  exports[`${prefix}_step`] = () => {
    new Float64Array(memory.buffer, 4096, 8).set([12.5, 30, 1, 2, 1, 4, 96, 112]);
    return 4096;
  };
  return { exports, state };
}

describe("rules_loader", () => {
  it("reads the world through the prefixed exports", () => {
    const { exports } = fakeExports("quest", {});
    expect(new Rules(exports, "quest").worldJson()).toBe('{"gold":1}');
  });

  it("passes the room code to _save_json", () => {
    const { exports, state } = fakeExports("quest", {});
    expect(new Rules(exports, "quest").saveEnvelope("BCDF")).toEqual({ room_code: "BCDF" });
    expect(state.lastInput).toBe("BCDF");
  });

  it("names every StepResult slot", () => {
    const { exports } = fakeExports("saga", {});
    expect(new Rules(exports, "saga").step(0, 1, 2, 3, 4)).toEqual({ x: 12.5, y: 30, column: 1, row: 2, isOnDoorway: true, destination: 4, arrivalX: 96, arrivalY: 112 });
  });

  it("maps _load_save answers 1 / 0 / -1", () => {
    for (const [code, expected] of [[1, SAVE_LOADED], [0, SAVE_REFUSED], [-1, SAVE_NEWER_THAN_THIS_BUILD]]) {
      const { exports, state } = fakeExports("quest", { loadSave: code });
      expect(new Rules(exports, "quest").loadSave({ world_json: "{}" })).toBe(expected);
      expect(state.lastInput).toBe('{"world_json":"{}"}');
    }
  });

  it("sends the room's world and the party copy to _adopt_room_world and maps its answers 1 / 2 / 0", () => {
    for (const [code, expected] of [[1, ADOPTED_FROM_PARTY_COPY], [2, ADOPTED_FROM_ROOM_WORLD_ONLY], [0, ADOPTION_REFUSED]]) {
      const { exports, state } = fakeExports("quest", { adopt: code });
      const answer = new Rules(exports, "quest").adoptRoomWorld({ worldIdentifier: "w-1", worldJson: "{}", partyCopy: { world_identifier: "w-1" } });
      expect(answer).toBe(expected);
      expect(JSON.parse(state.lastInput)).toEqual({ world_identifier: "w-1", world_json: "{}", party_copy: { world_identifier: "w-1" } });
    }
  });

  it("sends both envelopes to _compare_copies as first_envelope and second_envelope", () => {
    const { exports, state } = fakeExports("quest", { compare: '{"readable":true,"copy_relation":"different_world"}' });
    expect(new Rules(exports, "quest").compareCopies({ change_count: 1 }, { change_count: 2 })).toBe("different_world");
    expect(state.lastInput).toBe('{"first_envelope":{"change_count":1},"second_envelope":{"change_count":2}}');
  });

  it("reads the action manifest", () => {
    const { exports } = fakeExports("quest", { manifest: '{"list_of_actions":[{"action_identifier":"move","action_kind":"axis2"},{"action_identifier":"use","action_kind":"button"}]}' });
    expect(new Rules(exports, "quest").actionManifest()).toEqual([{ name: "move", kind: "axis2" }, { name: "use", kind: "button" }]);
  });

  it("calls a game's own JSON export with numbers then the text length", () => {
    const { exports, state } = fakeExports("quest", {});
    expect(new Rules(exports, "quest").extraJson("prompt", [3, 10.5, 20], "player-1")).toEqual({ place: 3, x: 10.5, y: 20 });
    expect(state.lastInput).toBe("player-1");
  });

  it("reads why the latest call was refused from _last_error", () => {
    const refusal = JSON.stringify({ export_name: "apply", error_class: "IndexError", message: "Index out of bounds" });
    expect(new Rules(fakeExports("quest", { lastError: refusal }).exports, "quest").lastError())
      .toEqual({ exportName: "apply", errorClass: "IndexError", message: "Index out of bounds" });
    expect(new Rules(fakeExports("quest", { lastError: "null" }).exports, "quest").lastError()).toBe(null);
    expect(new Rules(fakeExports("quest", {}).exports, "quest").lastError()).toBe(null);
  });

  it("names a missing export", () => {
    const { exports } = fakeExports("quest", {});
    expect(() => new Rules(exports, "quest").route(0, 0, 0, 0, 0)).toThrow(/quest_route/);
  });

  it("reports WebAssembly memory size", () => {
    const { exports } = fakeExports("quest", {});
    expect(new Rules(exports, "quest").memoryBytes()).toBe(65536);
  });

  it("normalizes copy relations and manifests", () => {
    expect(normalizeCopyRelation("Same")).toBe("same");
    expect(normalizeCopyRelation('{"readable":true,"copy_relation":"DifferentWorld"}')).toBe("different_world");
    expect(() => normalizeCopyRelation('{"readable":false,"copy_relation":"same"}')).toThrow(/could not read/);
    expect(normalizeCopyRelation('{"relation":"Ancestor"}')).toBe("ancestor");
    expect(normalizeCopyRelation("branch")).toBe("branch");
    expect(() => normalizeCopyRelation("Cousin")).toThrow(/unknown copy relation/);
    expect(normalizeActionManifest([{ name: "steer", kind: "axis1" }])).toEqual([{ name: "steer", kind: "axis1" }]);
  });

  it("prints WASI output with the [rules] prefix", () => {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const lines = [];
    const shim = wasiShim({ memory }, { log: (...args) => lines.push(["log", ...args]), warn: (...args) => lines.push(["warn", ...args]) });
    const view = new DataView(memory.buffer);
    const text = new TextEncoder().encode("hello\n");
    new Uint8Array(memory.buffer, 200, text.length).set(text);
    view.setUint32(100, 200, true);
    view.setUint32(104, text.length, true);
    expect(shim.fd_write(2, 100, 1, 300)).toBe(0);
    expect(view.getUint32(300, true)).toBe(text.length);
    expect(lines).toEqual([["warn", "[rules]", "hello"]]);
  });
});

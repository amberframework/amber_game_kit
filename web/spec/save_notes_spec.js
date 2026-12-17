import { describe, it, expect } from "./support/runner.js";
import {
  noteAfterDeviceWrite, markOpenedFromFile, takeOpenedFromFileMark,
  SAVED_ON_THIS_DEVICE, SAVE_NOT_KEPT, OPENED_FROM_A_SAVE_FILE,
} from "../../sample_game/web/js/save_notes.js";

const KEY = "sample_game.opened_from_file";

// A sessionStorage stand-in; refusing makes every call throw, as a private window's storage can.
function fakeStorage({ isRefusing = false } = {}) {
  const valuesByKey = new Map();
  const refuse = () => { throw new DOMException("refused", "SecurityError"); };
  return {
    valuesByKey,
    getItem: (key) => (isRefusing ? refuse() : (valuesByKey.has(key) ? valuesByKey.get(key) : null)),
    setItem: (key, value) => (isRefusing ? refuse() : valuesByKey.set(key, String(value))),
    removeItem: (key) => (isRefusing ? refuse() : valuesByKey.delete(key)),
  };
}

describe("sample game save notes (issue #26)", () => {
  it("names the three texts the Build a game stories promise, word for word", () => {
    expect(SAVED_ON_THIS_DEVICE).toBe("Saved on this device");
    expect(SAVE_NOT_KEPT).toBe("This device could not keep the save");
    expect(OPENED_FROM_A_SAVE_FILE).toBe("Opened from a save file");
  });

  it("shows Saved on this device after a stored write that followed a change", () => {
    expect(noteAfterDeviceWrite("", { isKept: true, isFirstWrite: false })).toBe(SAVED_ON_THIS_DEVICE);
    expect(noteAfterDeviceWrite(SAVED_ON_THIS_DEVICE, { isKept: true, isFirstWrite: false })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("shows Saved on this device again once a later write is kept after a refused one", () => {
    expect(noteAfterDeviceWrite(SAVE_NOT_KEPT, { isKept: true, isFirstWrite: false })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("leaves the note as it is for a writer's first write, which stores the world it starts with, not a change", () => {
    expect(noteAfterDeviceWrite("", { isKept: true, isFirstWrite: true })).toBe("");
    expect(noteAfterDeviceWrite(OPENED_FROM_A_SAVE_FILE, { isKept: true, isFirstWrite: true })).toBe(OPENED_FROM_A_SAVE_FILE);
  });

  it("replaces Opened from a save file with Saved on this device once the player changed the opened world", () => {
    expect(noteAfterDeviceWrite(OPENED_FROM_A_SAVE_FILE, { isKept: true, isFirstWrite: false })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("shows This device could not keep the save for every refused write, the first one and over any other note", () => {
    expect(noteAfterDeviceWrite("", { isKept: false, isFirstWrite: true })).toBe(SAVE_NOT_KEPT);
    expect(noteAfterDeviceWrite(SAVED_ON_THIS_DEVICE, { isKept: false, isFirstWrite: false })).toBe(SAVE_NOT_KEPT);
    expect(noteAfterDeviceWrite("Invite link copied", { isKept: false, isFirstWrite: false })).toBe(SAVE_NOT_KEPT);
  });

  it("leaves another note, such as Invite link copied, showing over a stored write", () => {
    expect(noteAfterDeviceWrite("Invite link copied", { isKept: true, isFirstWrite: false })).toBe("Invite link copied");
  });

  it("takes the opened-from-file mark of the save hosted after the reload, once", () => {
    const storage = fakeStorage();
    markOpenedFromFile(storage, KEY, "save-1");
    expect(storage.valuesByKey.get(KEY)).toBe("save-1");
    expect(takeOpenedFromFileMark(storage, KEY, "save-1")).toBe(true);
    expect(takeOpenedFromFileMark(storage, KEY, "save-1")).toBe(false);
    expect(storage.valuesByKey.has(KEY)).toBe(false);
  });

  it("answers false, and drops the mark, when another save is hosted", () => {
    const storage = fakeStorage();
    markOpenedFromFile(storage, KEY, "save-1");
    expect(takeOpenedFromFileMark(storage, KEY, "save-2")).toBe(false);
    expect(storage.valuesByKey.has(KEY)).toBe(false);
  });

  it("answers false with no mark and with no save id", () => {
    expect(takeOpenedFromFileMark(fakeStorage(), KEY, "save-1")).toBe(false);
    const storage = fakeStorage();
    markOpenedFromFile(storage, KEY, "save-1");
    expect(takeOpenedFromFileMark(storage, KEY, "")).toBe(false);
  });

  it("loses only the note when the storage refuses", () => {
    const storage = fakeStorage({ isRefusing: true });
    markOpenedFromFile(storage, KEY, "save-1");
    expect(takeOpenedFromFileMark(storage, KEY, "save-1")).toBe(false);
  });
});

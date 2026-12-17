import { describe, it, expect, wait } from "./support/runner.js";
import { CoalescedSaveWriter, WRITE_AT_MOST_EVERY_MS } from "../kit/device_saves.js";
import {
  noteAfterDeviceWrite, saveNoteWriterCallbacks, markOpenedFromFile, takeOpenedFromFileMark,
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

  it("shows Saved on this device after a stored write that followed a player change", () => {
    expect(noteAfterDeviceWrite("", { isKept: true, isAfterPlayerChange: true })).toBe(SAVED_ON_THIS_DEVICE);
    expect(noteAfterDeviceWrite(SAVED_ON_THIS_DEVICE, { isKept: true, isAfterPlayerChange: true })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("shows Saved on this device again once a later write is kept after a refused one", () => {
    expect(noteAfterDeviceWrite(SAVE_NOT_KEPT, { isKept: true, isAfterPlayerChange: true })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("leaves the note as it is for a write with no player change since the last, such as the world the page starts with", () => {
    expect(noteAfterDeviceWrite("", { isKept: true, isAfterPlayerChange: false })).toBe("");
    expect(noteAfterDeviceWrite(OPENED_FROM_A_SAVE_FILE, { isKept: true, isAfterPlayerChange: false })).toBe(OPENED_FROM_A_SAVE_FILE);
  });

  it("replaces Opened from a save file with Saved on this device once a player changed the opened world", () => {
    expect(noteAfterDeviceWrite(OPENED_FROM_A_SAVE_FILE, { isKept: true, isAfterPlayerChange: true })).toBe(SAVED_ON_THIS_DEVICE);
  });

  it("shows This device could not keep the save for every refused write, with or without a player change and over any other note", () => {
    expect(noteAfterDeviceWrite("", { isKept: false, isAfterPlayerChange: false })).toBe(SAVE_NOT_KEPT);
    expect(noteAfterDeviceWrite(SAVED_ON_THIS_DEVICE, { isKept: false, isAfterPlayerChange: true })).toBe(SAVE_NOT_KEPT);
    expect(noteAfterDeviceWrite("Invite link copied", { isKept: false, isAfterPlayerChange: true })).toBe(SAVE_NOT_KEPT);
  });

  it("leaves another note, such as Invite link copied, showing over a stored write", () => {
    expect(noteAfterDeviceWrite("Invite link copied", { isKept: true, isAfterPlayerChange: true })).toBe("Invite link copied");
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

// The page's startup, replayed through the writer and callbacks the page uses
// (sample_game.js openOrStartHostedWorld: a new writer, seatSelfOnHost's seat
// as changed({ isPlayerChange: false }), then changed() again, which the
// writer holds for WRITE_AT_MOST_EVERY_MS; the welcome lands inside that).
// Review of PR #54, MAJOR 1: the held second write showed "Saved on this
// device" with no player change, over "Opened from a save file".
class StoringSaves {
  constructor() { this.listOfStored = []; }
  async writeSnapshot(saveId, snapshot) {
    const record = { ...snapshot, save_id: saveId };
    this.listOfStored.push(record);
    return { outcome: "written", record };
  }
}

function fakePage() {
  const doc = new EventTarget();
  doc.visibilityState = "visible";
  return { doc, win: new EventTarget() };
}

function startHostedWorld(noteLine) {
  const { doc, win } = fakePage();
  const deviceSaves = new StoringSaves();
  const writer = new CoalescedSaveWriter({ deviceSaves, saveId: "host-save", snapshot: () => ({ room_code: "" }), doc, win, ...saveNoteWriterCallbacks(noteLine) });
  writer.changed({ isPlayerChange: false }); // seatSelfOnHost
  writer.changed(); // openOrStartHostedWorld
  return { writer, deviceSaves };
}

describe("sample game save notes through the page's startup (PR #54 review)", () => {
  it("keeps Opened from a save file past the held startup write, and shows Saved on this device only after a player's change", async () => {
    const noteLine = { textContent: "" };
    const { writer, deviceSaves } = startHostedWorld(noteLine);
    await wait(300);
    noteLine.textContent = OPENED_FROM_A_SAVE_FILE; // the host's welcome
    await wait(WRITE_AT_MOST_EVERY_MS + 200);
    expect(deviceSaves.listOfStored.length).toBe(2);
    expect(noteLine.textContent).toBe(OPENED_FROM_A_SAVE_FILE);
    writer.changed({ isPlayerChange: true }); // a use
    await writer.flush();
    expect(noteLine.textContent).toBe(SAVED_ON_THIS_DEVICE);
    writer.stop();
  });

  it("shows no note on a fresh start until a player's change is saved", async () => {
    const noteLine = { textContent: "" };
    const { writer, deviceSaves } = startHostedWorld(noteLine);
    await wait(WRITE_AT_MOST_EVERY_MS + 200);
    expect(deviceSaves.listOfStored.length).toBe(2);
    expect(noteLine.textContent).toBe("");
    writer.changed({ isPlayerChange: true });
    await writer.flush();
    expect(noteLine.textContent).toBe(SAVED_ON_THIS_DEVICE);
    writer.stop();
  });

  it("shows This device could not keep the save when the startup write is refused, and passes the error to warn", async () => {
    const noteLine = { textContent: "" };
    const listOfWarnings = [];
    const { doc, win } = fakePage();
    const refusingSaves = { writeSnapshot: async () => { throw new DOMException("quota", "QuotaExceededError"); } };
    const writer = new CoalescedSaveWriter({ deviceSaves: refusingSaves, saveId: "host-save", snapshot: () => ({ room_code: "" }), doc, win,
      ...saveNoteWriterCallbacks(noteLine, { warn: (error) => listOfWarnings.push(error.name) }) });
    writer.changed({ isPlayerChange: false });
    await writer.flush();
    expect(noteLine.textContent).toBe(SAVE_NOT_KEPT);
    expect(listOfWarnings).toEqual(["QuotaExceededError"]);
    writer.stop();
  });
});

import { describe, it, expect, wait } from "./support/runner.js";
import { DeviceSaves, CoalescedSaveWriter, newSaveId, sha256Hex, exportFileName, DATABASE_NAME, listOfPlayerIdsToReseat, MAX_RESEATED_PLAYER_IDS, mergedSaveRecord, listOfFormerRoomCodesWith } from "../kit/device_saves.js";
import { compareCopiesForSpecs } from "./support/compare_copies.js";

let databaseCounter = 0;

async function openFresh(options = {}) {
  databaseCounter += 1;
  const databaseName = `amber_game_kit_spec_${Date.now()}_${databaseCounter}`;
  const persistCalls = [];
  const storage = { persist: () => { persistCalls.push(true); return Promise.resolve(true); } };
  const saves = await DeviceSaves.open({ game: "quest", compareCopies: compareCopiesForSpecs, databaseName, storage, ...options });
  return { saves, persistCalls, databaseName };
}

async function envelope({ world = { gold: 3 }, worldIdentifier = "w-1", changeCount = 5, stints = [["s1", 0]], roomCode = "BCDF" } = {}) {
  const worldJson = JSON.stringify(world);
  return {
    kit_format_version: 1, game_identifier: "quest", game_format_version: 1, room_code: roomCode,
    world_identifier: worldIdentifier, change_count: changeCount,
    list_of_hosting_stints: stints.map(([stintIdentifier, firstChangeCount]) => ({ stint_identifier: stintIdentifier, first_change_count: firstChangeCount })),
    written_at_unix_ms: 1764500000000, world_sha256: await sha256Hex(worldJson), world_json: worldJson,
  };
}

function fakePage() {
  const doc = new EventTarget();
  doc.visibilityState = "visible";
  const win = new EventTarget();
  return { doc, win };
}

describe("device_saves", () => {
  it("makes 128-bit base32 save ids", () => {
    const id = newSaveId();
    expect(id.length).toBe(26);
    expect(/^[a-z2-7]+$/.test(id)).toBeTruthy();
    expect(newSaveId() === id).toBeFalsy();
  });

  it("hashes like the rules' world_sha256 (lowercase hex SHA-256 of UTF-8)", async () => {
    expect(await sha256Hex("abc")).toBe("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  });

  it("opens the amber_game_kit database with the three stores", async () => {
    expect(DATABASE_NAME).toBe("amber_game_kit");
    const { saves } = await openFresh();
    expect(Array.from(saves.db.objectStoreNames).sort()).toEqual(["party_copies", "saves", "tokens"]);
    saves.close();
  });

  it("round-trips saves, party copies and tokens in their record shapes", async () => {
    const { saves } = await openFresh();
    const save = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: ["QRST"], save_envelope: await envelope() };
    await saves.putSave(save);
    expect(await saves.getSave(save.save_id)).toEqual(save);
    const copy = { ...save, save_id: newSaveId() };
    await saves.putPartyCopy(copy);
    expect(await saves.listOfPartyCopies()).toEqual([copy]);
    await saves.putTokens(save.save_id, { reopenToken: "reopen-1" });
    await saves.putTokens(save.save_id, { seatToken: "seat-1" });
    expect(await saves.getTokens(save.save_id)).toEqual({ save_id: save.save_id, reopen_token: "reopen-1", seat_token: "seat-1" });
    expect(JSON.stringify(await saves.getSave(save.save_id))).toBeTruthy();
    expect(JSON.stringify((await saves.getSave(save.save_id)).save_envelope).includes("reopen-1")).toBeFalsy();
    await saves.deleteSave(save.save_id);
    expect(await saves.getSave(save.save_id)).toBeNull();
    expect(await saves.getTokens(save.save_id)).toBeNull();
    saves.close();
  });

  it("keeps the player id a save's seat token belongs to, and finds a player's own save of a room (R5-1)", async () => {
    const { saves } = await openFresh();
    const hosted = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    const adopted = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    await saves.putSave(hosted);
    await saves.putSave(adopted);
    await saves.putTokens(hosted.save_id, { reopenToken: "reopen-1", playerId: "p-host" });
    await saves.putTokens(adopted.save_id, { seatToken: "seat-2", playerId: "p-second-window" });
    await saves.putTokens(adopted.save_id, { reopenToken: "reopen-2" });
    expect((await saves.getTokens(adopted.save_id)).player_id).toBe("p-second-window");
    expect((await saves.findSaveOfPlayerInRoom("BCDF", "p-second-window")).save_id).toBe(adopted.save_id);
    expect((await saves.findSaveOfPlayerInRoom("BCDF", "p-host")).save_id).toBe(hosted.save_id);
    expect(await saves.findSaveOfPlayerInRoom("GHJK", "p-host")).toBeNull();
    expect(await saves.findSaveOfPlayerInRoom("BCDF", "p-stranger")).toBeNull();
    saves.close();
  });

  it("keeps every player id the room seated with the save, for the reopen after a relay restart (R4-m1)", async () => {
    const { saves } = await openFresh();
    const save = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    await saves.putSave(save);
    await saves.putTokens(save.save_id, { listOfSeatedPlayerIds: ["p-host", "p-guest-a"] });
    await saves.putTokens(save.save_id, { listOfSeatedPlayerIds: ["p-guest-a", "p-guest-b", "Bad Id!"] });
    expect((await saves.getTokens(save.save_id)).list_of_seated_player_ids).toEqual(["p-host", "p-guest-a", "p-guest-b"]);
    saves.close();
  });

  it("names the walkers and every id seen seated in a reopen, once each, at most 64 (R4-m1)", () => {
    expect(listOfPlayerIdsToReseat(["p-host"], ["p-host", "p-just-seated"], [7, "Bad Id!"])).toEqual(["p-host", "p-just-seated"]);
    const many = Array.from({ length: 80 }, (_, index) => `p-${index}`);
    expect(listOfPlayerIdsToReseat(many).length).toBe(MAX_RESEATED_PLAYER_IDS);
  });

  it("keeps the newest 64 ids once the list is full, and an id seen again counts as new (R6-m2)", async () => {
    const many = Array.from({ length: 80 }, (_, index) => `p-${index}`);
    const kept = listOfPlayerIdsToReseat(many);
    expect([kept[0], kept[kept.length - 1]]).toEqual(["p-16", "p-79"]);
    expect(listOfPlayerIdsToReseat(many, ["p-0"]).slice(-2)).toEqual(["p-79", "p-0"]);
    const { saves } = await openFresh();
    const save = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    await saves.putSave(save);
    await saves.putTokens(save.save_id, { listOfSeatedPlayerIds: many.slice(0, 64) });
    await saves.putTokens(save.save_id, { listOfSeatedPlayerIds: ["p-new-guest"] });
    const stored = (await saves.getTokens(save.save_id)).list_of_seated_player_ids;
    expect([stored.length, stored.includes("p-new-guest"), stored.includes("p-0")]).toEqual([64, true, false]);
    saves.close();
  });

  it("asks to persist storage after the first save only, and records the answer", async () => {
    const { saves, persistCalls } = await openFresh();
    expect(saves.persistAnswer).toBeNull();
    await saves.putSave({ save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() });
    await saves.putSave({ save_id: newSaveId(), room_code: "BCDG", list_of_former_room_codes: [], save_envelope: await envelope() });
    expect(persistCalls.length).toBe(1);
    expect(saves.persistAnswer).toBe(true);
    saves.close();
  });

  it("finds a save by its current or former room code, and keeps old codes on a move", async () => {
    const { saves } = await openFresh();
    const save = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: ["HJKL"], save_envelope: await envelope() };
    await saves.putSave(save);
    await saves.moveToRoomCode(save.save_id, "MNPQ");
    const moved = await saves.getSave(save.save_id);
    expect(moved.room_code).toBe("MNPQ");
    expect(moved.list_of_former_room_codes).toEqual(["HJKL", "BCDF"]);
    expect((await saves.findSaveByRoomCode("BCDF")).save_id).toBe(save.save_id);
    expect((await saves.findSaveByRoomCode("MNPQ")).save_id).toBe(save.save_id);
    expect(await saves.findSaveByRoomCode("ZZZZ")).toBeNull();
    saves.close();
  });

  it("records no empty former code when a save that never had a room moves to one (issue #14)", async () => {
    const { saves } = await openFresh();
    for (const neverHadARoom of ["", null, undefined]) {
      const save = { save_id: newSaveId(), room_code: neverHadARoom, list_of_former_room_codes: [], save_envelope: await envelope() };
      await saves.putSave(save);
      await saves.moveToRoomCode(save.save_id, "MNPQ");
      const moved = await saves.getSave(save.save_id);
      expect([neverHadARoom, moved.room_code, moved.list_of_former_room_codes]).toEqual([neverHadARoom, "MNPQ", []]);
    }
    // An empty code an earlier kit recorded is dropped on the next move; the shortest real code stays.
    const stale = { save_id: newSaveId(), room_code: "B", list_of_former_room_codes: ["", "HJKL"], save_envelope: await envelope() };
    await saves.putSave(stale);
    await saves.moveToRoomCode(stale.save_id, "MNPQ");
    expect((await saves.getSave(stale.save_id)).list_of_former_room_codes).toEqual(["HJKL", "B"]);
    expect(await saves.findSaveByRoomCode("")).toBeNull();
    saves.close();
  });

  it("records no empty former code when a descendant replaces a save that never had a room (issue #14)", async () => {
    const { saves } = await openFresh();
    const first = await saves.storeEnvelope(await envelope({ changeCount: 5, stints: [["s1", 0]] }), { roomCode: "" });
    expect(first.record.room_code).toBe("");
    const ahead = await saves.storeEnvelope(await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 6]] }), { roomCode: "MNPQ" });
    expect([ahead.outcome, ahead.record.room_code, ahead.record.list_of_former_room_codes]).toEqual(["replaced", "MNPQ", []]);
    saves.close();
  });

  it("writes no empty former code from a snapshot or a stored record (issue #14)", () => {
    const merged = mergedSaveRecord("s-1", { room_code: "", list_of_former_room_codes: [""] }, { room_code: "MNPQ", list_of_former_room_codes: ["", "HJKL"] });
    expect([merged.room_code, merged.list_of_former_room_codes]).toEqual(["MNPQ", ["HJKL"]]);
    expect(listOfFormerRoomCodesWith({ list_of_former_room_codes: ["HJKL"] }, "")).toEqual(["HJKL"]);
    expect(listOfFormerRoomCodesWith({}, "B")).toEqual(["B"]);
  });

  it("coalesces the host's writes to at most one per interval", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    let gold = 0;
    const world = await envelope();
    const writer = saves.writerFor("host-save", () => ({ room_code: "BCDF", save_envelope: { ...world, change_count: gold } }), { intervalMs: 150, doc, win });
    for (let index = 0; index < 10; index += 1) { gold += 1; writer.changed(); }
    expect(writer.writeCount).toBe(1); // the first change writes at once
    await wait(60);
    gold += 1;
    writer.changed();
    expect(writer.writeCount).toBe(1);
    await wait(160);
    expect(writer.writeCount).toBe(2); // one trailing write for everything since
    await writer.flush();
    expect((await saves.getSave("host-save")).save_envelope.change_count).toBe(11);
    await wait(200);
    expect(writer.writeCount).toBe(2); // nothing changed, nothing written
    writer.stop();
    saves.close();
  });

  it("keeps the stored former room codes when the writer writes after a code change", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    const world = await envelope();
    let roomCode = "BCDF";
    const writer = saves.writerFor("host-save", () => ({ room_code: roomCode, save_envelope: world }), { intervalMs: 0, doc, win });
    writer.changed();
    await writer.flush();
    await saves.moveToRoomCode("host-save", "MNPQ");
    roomCode = "MNPQ";
    writer.changed();
    await writer.flush();
    writer.changed();
    await writer.flush();
    const stored = await saves.getSave("host-save");
    expect(stored.room_code).toBe("MNPQ");
    expect(stored.list_of_former_room_codes).toEqual(["BCDF"]);
    expect((await saves.findSaveByRoomCode("BCDF")).save_id).toBe("host-save");
    writer.stop();
    saves.close();
  });

  it("adds the stored code to the former codes when a snapshot names a new code before any move", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    const world = await envelope();
    let roomCode = "BCDF";
    const writer = saves.writerFor("host-save", () => ({ room_code: roomCode, save_envelope: world }), { intervalMs: 0, doc, win });
    writer.changed();
    await writer.flush();
    roomCode = "MNPQ";
    writer.changed();
    await writer.flush();
    expect((await saves.getSave("host-save")).list_of_former_room_codes).toEqual(["BCDF"]);
    writer.stop();
    saves.close();
  });

  // kit#26: the sample game's save notes hear each write through these.
  it("tells onWritten each stored write with its number, counted from 1, and whether a player change came since the last write", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    const world = await envelope();
    const listOfWrites = [];
    const writer = saves.writerFor("host-save", () => ({ room_code: "BCDF", save_envelope: world }),
      { intervalMs: 0, doc, win, onWritten: (record, write) => listOfWrites.push([record.save_id, write.writeNumber, write.isAfterPlayerChange]) });
    writer.changed();
    await writer.flush();
    writer.changed({ isPlayerChange: true });
    await writer.flush();
    writer.changed({ isPlayerChange: false });
    await writer.flush();
    expect(listOfWrites).toEqual([["host-save", 1, false], ["host-save", 2, true], ["host-save", 3, false]]);
    writer.stop();
    saves.close();
  });

  it("counts a player change made while a write waits for the interval in that write, then starts over", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    const world = await envelope();
    const listOfWrites = [];
    const writer = saves.writerFor("host-save", () => ({ room_code: "BCDF", save_envelope: world }),
      { intervalMs: 100, doc, win, onWritten: (_record, write) => listOfWrites.push([write.writeNumber, write.isAfterPlayerChange]) });
    writer.changed();
    writer.changed();
    writer.changed({ isPlayerChange: true });
    writer.changed();
    await wait(150);
    await writer.flush();
    writer.changed();
    await wait(150);
    await writer.flush();
    expect(listOfWrites).toEqual([[1, false], [2, true], [3, false]]);
    writer.stop();
    saves.close();
  });

  it("reports a refused write to onWriteRefused, answers null and writes the next change", async () => {
    const { doc, win } = fakePage();
    let isRefusing = true;
    const listOfStored = [];
    const refusingSaves = {
      writeSnapshot: async (saveId, snapshot) => {
        if (isRefusing) throw new DOMException("quota", "QuotaExceededError");
        const record = { ...snapshot, save_id: saveId };
        listOfStored.push(record);
        return { outcome: "written", record };
      },
    };
    const listOfRefusals = [];
    const listOfWrites = [];
    const writer = new CoalescedSaveWriter({
      deviceSaves: refusingSaves, saveId: "host-save", snapshot: () => ({ room_code: "BCDF" }), intervalMs: 0, doc, win,
      onWritten: (_record, write) => listOfWrites.push(write.writeNumber),
      onWriteRefused: (error, write) => listOfRefusals.push([error.name, write.writeNumber, write.isAfterPlayerChange]),
    });
    writer.changed({ isPlayerChange: true });
    expect(await writer.flush()).toBeNull();
    expect(listOfRefusals).toEqual([["QuotaExceededError", 1, true]]);
    isRefusing = false;
    writer.changed();
    expect((await writer.flush()).save_id).toBe("host-save");
    expect(listOfWrites).toEqual([2]);
    expect(listOfStored.length).toBe(1);
    writer.stop();
  });

  it("rejects the flush of a refused write without onWriteRefused, and still writes the next change", async () => {
    const { doc, win } = fakePage();
    let isRefusing = true;
    const refusingSaves = {
      writeSnapshot: async (saveId, snapshot) => {
        if (isRefusing) throw new Error("refused");
        return { outcome: "written", record: { ...snapshot, save_id: saveId } };
      },
    };
    const writer = new CoalescedSaveWriter({ deviceSaves: refusingSaves, saveId: "host-save", snapshot: () => ({ room_code: "BCDF" }), intervalMs: 0, doc, win });
    writer.changed();
    let refusal = null;
    try { await writer.flush(); } catch (error) { refusal = error; }
    expect(refusal && refusal.message).toBe("refused");
    isRefusing = false;
    writer.changed();
    expect((await writer.flush()).save_id).toBe("host-save");
    writer.stop();
  });

  it("writes at once when the page is hidden or unloaded", async () => {
    const { saves } = await openFresh();
    const { doc, win } = fakePage();
    let count = 0;
    const world = await envelope();
    const writer = saves.writerFor("host-save", () => ({ room_code: "BCDF", save_envelope: { ...world, change_count: count } }), { intervalMs: 10000, doc, win });
    count = 1; writer.changed();
    count = 2; writer.changed();
    expect(writer.writeCount).toBe(1);
    doc.visibilityState = "hidden";
    doc.dispatchEvent(new Event("visibilitychange"));
    expect(writer.writeCount).toBe(2);
    count = 3; writer.changed();
    win.dispatchEvent(new Event("pagehide"));
    expect(writer.writeCount).toBe(3);
    await writer.flush();
    expect((await saves.getSave("host-save")).save_envelope.change_count).toBe(3);
    writer.stop();
    saves.close();
  });

  it("names export files <game>-<CODE>-<date>.json", () => {
    expect(exportFileName("quest", "BCDF", new Date(2026, 10, 30, 12))).toBe("quest-BCDF-2026-11-30.json");
  });

  it("exports through the share sheet with a file where supported, carrying no tokens", async () => {
    const { saves } = await openFresh();
    const record = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    await saves.putTokens(record.save_id, { reopenToken: "secret-reopen" });
    const shared = [];
    const nav = { canShare: (data) => Boolean(data.files), share: (data) => { shared.push(data); return Promise.resolve(); } };
    expect(await saves.exportToFile(record, { nav, date: new Date(2026, 10, 30), download: () => { throw new Error("no download"); } })).toBe("shared");
    const file = shared[0].files[0];
    expect(file.name).toBe("quest-BCDF-2026-11-30.json");
    const text = await file.text();
    expect(JSON.parse(text)).toEqual(record.save_envelope);
    expect(text.includes("secret-reopen")).toBeFalsy();
    saves.close();
  });

  it("downloads the file where the share sheet takes no files", async () => {
    const { saves } = await openFresh();
    const record = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope() };
    const downloaded = [];
    const nav = { share: () => Promise.resolve(), canShare: () => false };
    expect(await saves.exportToFile(record, { nav, download: (file) => downloaded.push(file) })).toBe("downloaded");
    expect(downloaded.length).toBe(1);
    expect(downloaded[0].type).toBe("application/json");
    saves.close();
  });

  it("imports a file whose world_sha256 matches, and refuses a tampered one", async () => {
    const { saves } = await openFresh();
    const good = await envelope({ world: { gold: 7 } });
    const imported = await saves.importFromFile(new File([JSON.stringify(good)], "quest-BCDF-2026-11-30.json"));
    expect(imported.outcome).toBe("stored");
    expect(imported.record.save_envelope).toEqual(good);
    expect(imported.record.room_code).toBe("BCDF");

    const tampered = { ...(await envelope({ world: { gold: 7 }, worldIdentifier: "w-2" })), world_json: JSON.stringify({ gold: 7000 }) };
    expect((await saves.importFromFile(new File([JSON.stringify(tampered)], "x.json"))).outcome).toBe("refused_sha_mismatch");
    expect((await saves.importFromFile(new File(["not json"], "x.json"))).outcome).toBe("refused_unreadable");
    expect((await saves.importFromFile(new File([JSON.stringify({ hello: 1 })], "x.json"))).outcome).toBe("refused_unreadable");
    expect((await saves.listOfSaves()).length).toBe(1);
    saves.close();
  });

  it("replaces a stored copy only with a descendant and keeps a branch as its own entry", async () => {
    const { saves } = await openFresh();
    const first = await saves.storeEnvelope(await envelope({ changeCount: 5, stints: [["s1", 0]] }));
    expect(first.outcome).toBe("stored");
    expect((await saves.storeEnvelope(await envelope({ changeCount: 5, stints: [["s1", 0]] }))).outcome).toBe("already_have");
    expect((await saves.storeEnvelope(await envelope({ changeCount: 3, stints: [["s1", 0]] }))).outcome).toBe("already_have");
    const ahead = await saves.storeEnvelope(await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 6]] }));
    expect(ahead.outcome).toBe("replaced");
    expect(ahead.record.save_id).toBe(first.record.save_id);
    // Played on separately from change 5 under another host: a branch.
    const branch = await saves.storeEnvelope(await envelope({ changeCount: 8, stints: [["s1", 0], ["s3", 6]] }));
    expect(branch.outcome).toBe("stored");
    expect(branch.record.save_id === first.record.save_id).toBeFalsy();
    expect((await saves.storeEnvelope(await envelope({ worldIdentifier: "w-other" }))).outcome).toBe("stored");
    expect((await saves.listOfSaves()).length).toBe(3);
    saves.close();
  });

  // Every write and every adoption into a stored save goes through the copy
  // comparison (design 5.4 "Copies never replace each other without a tap";
  // review 7, R7-1): only `same` or a `descendant` overwrites a record.
  async function writeThroughWriter(saves, saveId, saveEnvelope, roomCode = "BCDF") {
    const { doc, win } = fakePage();
    const listOfKeptApart = [];
    const writer = saves.writerFor(saveId, () => ({ room_code: roomCode, save_envelope: saveEnvelope }),
      { intervalMs: 0, doc, win, onKeptApart: (record, formerSaveId) => listOfKeptApart.push([record.save_id, formerSaveId]) });
    writer.changed();
    await writer.flush();
    writer.stop();
    return { writer, listOfKeptApart };
  }

  async function storedSave(saves, saveEnvelope) {
    const record = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: saveEnvelope };
    await saves.putSave(record);
    return record;
  }

  it("writes the same copy over its stored record", async () => {
    const { saves } = await openFresh();
    const stored = await storedSave(saves, await envelope({ changeCount: 5 }));
    const { listOfKeptApart } = await writeThroughWriter(saves, stored.save_id, await envelope({ changeCount: 5 }));
    expect(listOfKeptApart).toEqual([]);
    expect((await saves.listOfSaves()).length).toBe(1);
    saves.close();
  });

  it("writes a descendant over its stored record", async () => {
    const { saves } = await openFresh();
    const stored = await storedSave(saves, await envelope({ changeCount: 5 }));
    const { listOfKeptApart } = await writeThroughWriter(saves, stored.save_id, await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 5]] }));
    expect(listOfKeptApart).toEqual([]);
    expect((await saves.getSave(stored.save_id)).save_envelope.change_count).toBe(9);
    expect((await saves.listOfSaves()).length).toBe(1);
    saves.close();
  });

  it("keeps an ancestor apart in a save of its own and the newer record, as it was, as an other-branch entry (R8-m3)", async () => {
    const { saves } = await openFresh();
    const newer = await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 5]] });
    const stored = await storedSave(saves, newer);
    const { writer, listOfKeptApart } = await writeThroughWriter(saves, stored.save_id, await envelope({ changeCount: 3 }));
    expect((await saves.getSave(stored.save_id)).save_envelope).toEqual(newer);
    expect(listOfKeptApart.length).toBe(1);
    expect(listOfKeptApart[0][1]).toBe(stored.save_id);
    expect(writer.saveId).toBe(listOfKeptApart[0][0]);
    // The copy in play is never the one set aside: the writer's save is an
    // ordinary save, reported and reopened; the stored newer one is listed.
    expect(Boolean((await saves.getSave(writer.saveId)).is_other_branch)).toBe(false);
    const listOfBranches = await saves.listOfOtherBranches();
    expect(listOfBranches.map((record) => [record.save_id, record.save_envelope.change_count])).toEqual([[stored.save_id, 9]]);
    expect((await saves.findNewestSaveOfWorld("w-1")).save_id).toBe(writer.saveId);
    saves.close();
  });

  it("R8-m3: a writer's write over a save flagged as an other branch makes it an ordinary save again", async () => {
    const { saves } = await openFresh();
    const stored = await storedSave(saves, await envelope({ changeCount: 5 }));
    await saves.keepAsOtherBranch(stored.save_id);
    await writeThroughWriter(saves, stored.save_id, await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 5]] }));
    const written = await saves.getSave(stored.save_id);
    expect([written.save_envelope.change_count, Boolean(written.is_other_branch), written.kept_at_unix_ms]).toEqual([9, false, undefined]);
    expect(await saves.listOfOtherBranches()).toEqual([]);
    saves.close();
  });

  it("keeps a branch apart as an other-branch entry, and later writes of it go to that entry", async () => {
    const { saves } = await openFresh();
    const mine = await envelope({ changeCount: 8, stints: [["s1", 0], ["s2", 5]] });
    const stored = await storedSave(saves, mine);
    const { doc, win } = fakePage();
    let count = 7;
    const otherStints = [{ stint_identifier: "s1", first_change_count: 0 }, { stint_identifier: "s3", first_change_count: 5 }];
    const writer = saves.writerFor(stored.save_id, () => ({ room_code: "BCDF", save_envelope: { ...mine, change_count: count, list_of_hosting_stints: otherStints } }), { intervalMs: 0, doc, win });
    writer.changed();
    await writer.flush();
    count = 10;
    writer.changed();
    await writer.flush();
    writer.stop();
    expect((await saves.getSave(stored.save_id)).save_envelope).toEqual(mine);
    expect(writer.saveId === stored.save_id).toBeFalsy();
    expect((await saves.getSave(writer.saveId)).save_envelope.change_count).toBe(10);
    expect((await saves.listOfSaves()).length).toBe(2);
    saves.close();
  });

  it("keeps a different world apart rather than writing it over a stored save", async () => {
    const { saves } = await openFresh();
    const stored = await storedSave(saves, await envelope());
    const { writer } = await writeThroughWriter(saves, stored.save_id, await envelope({ worldIdentifier: "w-2" }));
    expect((await saves.getSave(stored.save_id)).save_envelope.world_identifier).toBe("w-1");
    expect((await saves.getSave(writer.saveId)).save_envelope.world_identifier).toBe("w-2");
    saves.close();
  });

  it("R7-1: a room's older world adopted by a promoted phone leaves its newer save S2 intact and reachable", async () => {
    const { saves } = await openFresh();
    // S2: the promoted phone played the friend's world two Uses further (stints a, b).
    const s2 = await storedSave(saves, await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }));
    await saves.putTokens(s2.save_id, { playerId: "p-phone", reopenToken: "9999999999.reopen", seatToken: "seat" });
    // The friend reopened from its own save, an hour behind (stints a, c), and the phone is promoted again.
    const roomWorld = await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] });
    const choice = await saves.chooseSaveForAdoptedWorld({ code: "BCDF", playerId: "p-phone", envelope: roomWorld });
    expect(choice.outcome).toBe("kept_apart");
    expect(choice.saveId === s2.save_id).toBeFalsy();
    await writeThroughWriter(saves, choice.saveId, roomWorld);
    // Even a writer pointed at S2 itself cannot write the older world over it.
    await writeThroughWriter(saves, s2.save_id, roomWorld);
    expect((await saves.getSave(s2.save_id)).save_envelope.change_count).toBe(3);
    expect((await saves.listOfOtherBranches()).some((record) => record.save_id === s2.save_id)).toBeTruthy();
    // S2 no longer reopens the room: the adopted save holds the room now.
    expect((await saves.getTokens(s2.save_id)).reopen_token).toBe("");
    expect(await saves.findSaveOfPlayerInRoom("BCDF", "p-phone")).toBeNull();
    saves.close();
  });

  it("continues the kept save when the room's world descends from it", async () => {
    const { saves } = await openFresh();
    const s2 = await storedSave(saves, await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }));
    await saves.putTokens(s2.save_id, { playerId: "p-phone" });
    const choice = await saves.chooseSaveForAdoptedWorld({ code: "BCDF", playerId: "p-phone", envelope: await envelope({ changeCount: 5, stints: [["a", 0], ["b", 1], ["d", 3]] }) });
    expect([choice.outcome, choice.saveId]).toEqual(["continued", s2.save_id]);
    const fresh = await saves.chooseSaveForAdoptedWorld({ code: "GHJK", playerId: "p-phone", envelope: await envelope() });
    expect(fresh.outcome).toBe("new");
    expect(fresh.saveId === s2.save_id).toBeFalsy();
    saves.close();
  });

  it("finds a player's save under a former room code too, and never an other-branch entry (R7-m2)", async () => {
    const { saves } = await openFresh();
    const moved = await storedSave(saves, await envelope());
    await saves.putTokens(moved.save_id, { playerId: "p-phone" });
    await saves.moveToRoomCode(moved.save_id, "MNPQ");
    expect((await saves.findSaveOfPlayerInRoom("BCDF", "p-phone")).save_id).toBe(moved.save_id);
    expect((await saves.findSaveOfPlayerInRoom("MNPQ", "p-phone")).save_id).toBe(moved.save_id);
    await saves.keepAsOtherBranch(moved.save_id);
    expect(await saves.findSaveOfPlayerInRoom("MNPQ", "p-phone")).toBeNull();
    saves.close();
  });

  it("starts from an offered copy in a new save, keeping the host's own copy as an other-branch entry with no reopen token", async () => {
    const { saves } = await openFresh();
    const own = await storedSave(saves, await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }));
    await saves.putTokens(own.save_id, { playerId: "p-friend", reopenToken: "9999999999.reopen", seatToken: "seat-f", listOfSeatedPlayerIds: ["p-friend", "p-phone"] });
    const offered = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1], ["e", 3]] });
    const record = await saves.startFromOfferedCopy({ ownSaveId: own.save_id, envelope: offered, roomCode: "BCDF" });
    expect(record.save_id === own.save_id).toBeFalsy();
    expect((await saves.getSave(record.save_id)).save_envelope).toEqual(offered);
    expect((await saves.getSave(own.save_id)).save_envelope.change_count).toBe(1);
    expect((await saves.getSave(own.save_id)).is_other_branch).toBe(true);
    const tokens = await saves.getTokens(record.save_id);
    expect([tokens.player_id, tokens.reopen_token, tokens.seat_token, tokens.list_of_seated_player_ids]).toEqual(["p-friend", "9999999999.reopen", "seat-f", ["p-friend", "p-phone"]]);
    expect((await saves.getTokens(own.save_id)).reopen_token).toBe("");
    saves.close();
  });

  it("finds the newest save of a world for a copy report, leaving other branches out", async () => {
    const { saves } = await openFresh();
    await storedSave(saves, await envelope({ changeCount: 2 }));
    const newest = await storedSave(saves, await envelope({ changeCount: 6, stints: [["s1", 0], ["s2", 3]] }));
    const branch = await storedSave(saves, await envelope({ changeCount: 40, stints: [["s1", 0], ["s9", 1]] }));
    await saves.keepAsOtherBranch(branch.save_id);
    await storedSave(saves, await envelope({ changeCount: 99, worldIdentifier: "w-other" }));
    expect((await saves.findNewestSaveOfWorld("w-1")).save_id).toBe(newest.save_id);
    expect(await saves.findNewestSaveOfWorld("w-none")).toBeNull();
    saves.close();
  });

  // Kit issues #11 item 3 and #2 (R9-m1).
  function partyCopy(saveEnvelope, saveId = `party-${saveEnvelope.world_identifier}`) {
    return { save_id: saveId, room_code: "BCDF", list_of_former_room_codes: [], save_envelope: saveEnvelope };
  }

  it("an older party copy never replaces a newer one; both stay", async () => {
    const { saves } = await openFresh();
    const newer = await envelope({ changeCount: 6, stints: [["s1", 0], ["s2", 3]] });
    const older = await envelope({ changeCount: 2 });
    expect((await saves.putPartyCopy(partyCopy(newer))).outcome).toBe("stored");
    const answer = await saves.putPartyCopy(partyCopy(older));
    expect(answer.outcome).toBe("stored");
    expect(answer.record.save_id === "party-w-1").toBeFalsy();
    expect((await saves.getPartyCopy("party-w-1")).save_envelope).toEqual(newer);
    const listOfCounts = (await saves.listOfPartyCopies()).map((record) => record.save_envelope.change_count).sort();
    expect(listOfCounts).toEqual([2, 6]);
    // The same copy again stores nothing; a descendant replaces the copy it descends from, under its save_id.
    expect((await saves.putPartyCopy(partyCopy(newer))).outcome).toBe("already_have");
    const newest = await envelope({ changeCount: 9, stints: [["s1", 0], ["s2", 3]] });
    const replaced = await saves.putPartyCopy(partyCopy(newest));
    expect([replaced.outcome, replaced.record.save_id]).toEqual(["replaced", "party-w-1"]);
    // It descends from the older copy too, which it replaces as well (review of PR #13, n2).
    expect((await saves.listOfPartyCopies()).map((record) => record.save_envelope.change_count).sort()).toEqual([9]);
    saves.close();
  });

  it("a branch party copy is its own entry", async () => {
    const { saves } = await openFresh();
    const first = await envelope({ changeCount: 6, stints: [["s1", 0], ["s2", 3]] });
    const branch = await envelope({ changeCount: 7, stints: [["s1", 0], ["s9", 3]] });
    await saves.putPartyCopy(partyCopy(first));
    const answer = await saves.putPartyCopy(partyCopy(branch));
    expect(answer.outcome).toBe("stored");
    const listOfStored = await saves.listOfPartyCopies();
    expect(listOfStored.length).toBe(2);
    expect((await saves.getPartyCopy("party-w-1")).save_envelope).toEqual(first);
    expect((await saves.getPartyCopy(answer.record.save_id)).save_envelope).toEqual(branch);
    // A copy of another world never touches them.
    await saves.putPartyCopy(partyCopy(await envelope({ worldIdentifier: "w-2" })));
    expect((await saves.listOfPartyCopies()).length).toBe(3);
    // A later copy of the branch replaces the branch entry, not the first copy.
    const branchLater = await envelope({ changeCount: 8, stints: [["s1", 0], ["s9", 3]] });
    const later = await saves.putPartyCopy(partyCopy(branchLater));
    expect([later.outcome, later.record.save_id]).toEqual(["replaced", answer.record.save_id]);
    expect((await saves.getPartyCopy("party-w-1")).save_envelope).toEqual(first);
    saves.close();
  });

  it("stores party copies in the order they were put, so an older one never lands last (review of PR #13, n1)", async () => {
    const { saves } = await openFresh();
    const older = await envelope({ changeCount: 3, stints: [["s1", 0]] });
    const newer = await envelope({ changeCount: 4, stints: [["s1", 0]] });
    const listOfAnswers = await Promise.all([saves.putPartyCopy(partyCopy(older)), saves.putPartyCopy(partyCopy(newer))]);
    expect(listOfAnswers.map((answer) => answer.outcome)).toEqual(["stored", "replaced"]);
    expect((await saves.listOfPartyCopies()).map((record) => record.save_envelope.change_count)).toEqual([4]);
    saves.close();
  });

  it("the newest copy of a world may be a party copy", async () => {
    const { saves } = await openFresh();
    await storedSave(saves, await envelope({ changeCount: 4 }));
    await saves.putPartyCopy(partyCopy(await envelope({ changeCount: 7, stints: [["s1", 0], ["s2", 5]] })));
    const newest = await saves.findNewestSaveOfWorld("w-1");
    expect([newest.save_id, newest.save_envelope.change_count]).toEqual(["party-w-1", 7]);
    expect((await saves.findSaveOrPartyCopy("party-w-1")).isPartyCopy).toBe(true);
    // A newer save wins over the party copy.
    const save = await storedSave(saves, await envelope({ changeCount: 12, stints: [["s1", 0], ["s3", 5]] }));
    expect((await saves.findNewestSaveOfWorld("w-1")).save_id).toBe(save.save_id);
    expect((await saves.findSaveOrPartyCopy(save.save_id)).isPartyCopy).toBe(false);
    expect(await saves.findSaveOrPartyCopy("party-none")).toBeNull();
    saves.close();
  });

  it("the host keeps its reopen token after playing from an offered copy", async () => {
    const { saves } = await openFresh();
    // The host's save is ahead of the copy in play: its final write is kept apart (R9-m1).
    const own = await storedSave(saves, await envelope({ changeCount: 8, stints: [["a", 0], ["c", 1]] }));
    await saves.putTokens(own.save_id, { playerId: "p-host", reopenToken: "9999999999.reopen", seatToken: "seat-h" });
    const ownSnapshot = { room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope({ changeCount: 2, stints: [["a", 0], ["c", 1]] }) };
    const offered = await envelope({ changeCount: 5, stints: [["a", 0], ["b", 1], ["e", 3]] });
    const record = await saves.startFromOfferedCopy({ ownSaveId: own.save_id, envelope: offered, roomCode: "BCDF", ownSnapshot });
    const tokens = await saves.getTokens(record.save_id);
    expect([tokens.player_id, tokens.reopen_token, tokens.seat_token]).toEqual(["p-host", "9999999999.reopen", "seat-h"]);
    expect((await saves.getSave(record.save_id)).save_envelope).toEqual(offered);
    // Both of the host's copies stay, as other-branch entries; only the copy in play holds the token.
    const listOfBranches = await saves.listOfOtherBranches();
    expect(listOfBranches.map((branch) => branch.save_envelope.change_count).sort()).toEqual([2, 8]);
    expect((await saves.getTokens(own.save_id)).reopen_token).toBe("");
    expect((await saves.getSave(record.save_id)).is_other_branch).toBeFalsy();
    // A final write that lands on the host's save is written there before the move.
    const second = await openFresh();
    const ownToo = await storedSave(second.saves, await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }));
    await second.saves.putTokens(ownToo.save_id, { reopenToken: "9999999999.second" });
    const snapshotAhead = { room_code: "BCDF", list_of_former_room_codes: [], save_envelope: await envelope({ changeCount: 2, stints: [["a", 0], ["c", 1]] }) };
    const moved = await second.saves.startFromOfferedCopy({ ownSaveId: ownToo.save_id, envelope: offered, roomCode: "BCDF", ownSnapshot: snapshotAhead });
    expect((await second.saves.getTokens(moved.save_id)).reopen_token).toBe("9999999999.second");
    expect((await second.saves.getSave(ownToo.save_id)).save_envelope.change_count).toBe(2);
    expect((await second.saves.listOfOtherBranches()).map((branch) => branch.save_id)).toEqual([ownToo.save_id]);
    saves.close();
    second.saves.close();
  });

  it("compares copies through the rules when given rules", async () => {
    const calls = [];
    const rules = { compareCopies: (first, second) => { calls.push([first.change_count, second.change_count]); return "same"; } };
    const { saves } = await openFresh({ compareCopies: null, rules });
    await saves.storeEnvelope(await envelope({ changeCount: 1 }));
    expect((await saves.storeEnvelope(await envelope({ changeCount: 2 }))).outcome).toBe("already_have");
    expect(calls).toEqual([[2, 1]]);
    saves.close();
  });

  it("refuses to open without the rules' comparison", async () => {
    let message = null;
    try { await DeviceSaves.open({ game: "quest", databaseName: "amber_game_kit_spec_refused" }); } catch (error) { message = error.message; }
    expect(message).toContain("_compare_copies");
  });
});

describe("compare_copies stand-in (spec support)", () => {
  const make = (worldIdentifier, changeCount, stints) => ({
    world_identifier: worldIdentifier, change_count: changeCount,
    list_of_hosting_stints: stints.map(([id, first]) => ({ stint_identifier: id, first_change_count: first })),
  });
  it("answers the five relations of design 4.2", () => {
    expect(compareCopiesForSpecs(make("w", 5, [["a", 0]]), make("w", 5, [["a", 0]]))).toBe("same");
    expect(compareCopiesForSpecs(make("w", 3, [["a", 0]]), make("w", 9, [["a", 0], ["b", 6]]))).toBe("ancestor");
    expect(compareCopiesForSpecs(make("w", 9, [["a", 0], ["b", 6]]), make("w", 3, [["a", 0]]))).toBe("descendant");
    expect(compareCopiesForSpecs(make("w", 8, [["a", 0]]), make("w", 9, [["a", 0], ["b", 6]]))).toBe("branch");
    expect(compareCopiesForSpecs(make("w", 8, [["a", 0], ["c", 6]]), make("w", 9, [["a", 0], ["b", 6]]))).toBe("branch");
    expect(compareCopiesForSpecs(make("w", 1, [["a", 0]]), make("v", 1, [["a", 0]]))).toBe("different_world");
  });
});

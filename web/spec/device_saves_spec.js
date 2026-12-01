import { describe, it, expect, wait } from "./support/runner.js";
import { DeviceSaves, newSaveId, sha256Hex, exportFileName, DATABASE_NAME, listOfPlayerIdsToReseat, MAX_RESEATED_PLAYER_IDS } from "../kit/device_saves.js";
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

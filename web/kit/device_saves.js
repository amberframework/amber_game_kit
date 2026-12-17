// Saves kept on the phone (design 5.4): IndexedDB database `amber_game_kit`
// with three object stores, all keyed by `save_id`:
//   saves          { save_id, room_code, list_of_former_room_codes, save_envelope }
//   party_copies   the same shape, for other hosts' saves this phone holds;
//                  a stored copy is replaced only by itself or a descendant,
//                  so older copies and branches stay as entries of their own
//   tokens         { save_id, reopen_token?, seat_token? }, never inside an envelope
// A save record may also carry `is_other_branch: true` and `kept_at_unix_ms`:
// a copy kept beside the one in play because neither descends from the other
// (or the player chose the other), listed for the player to open or export.
// `save_envelope` is the rules' SaveEnvelope (design 4.2) as an object. The
// record's room_code is authoritative; the envelope's is the code at write time.
//
// Copies are compared through the rules export `_compare_copies`
// (Rules#compareCopies), so phones and the Crystal specs share one rule. A page
// passes its Rules; only the page specs pass a stand-in comparison.
//
// Copies never replace each other without a tap (design 5.4; review 7, R7-1):
// every write into a stored save (the host's writer, an adopted world, an
// imported file) goes through the comparison, and a record is overwritten
// only by the same copy or a descendant of it. Anything else is stored as its
// own "other branch" entry, so nothing is dropped.

import { PLAYER_ID_PATTERN } from "./player_id.js";

export const DATABASE_NAME = "amber_game_kit";
export const DATABASE_VERSION = 1;
export const SAVES = "saves";
export const PARTY_COPIES = "party_copies";
export const TOKENS = "tokens";
export const WRITE_AT_MOST_EVERY_MS = 1000;
// The relay keeps at most this many players of a reopened save (registry.cr's
// MAX_REMEMBERED_PLAYER_IDS); a page names the same number.
export const MAX_RESEATED_PLAYER_IDS = 64;
// The relations under which a copy may be written over a stored one.
export const LIST_OF_OVERWRITING_RELATIONS = Object.freeze(["same", "descendant"]);

export function isOverwritingRelation(relation) {
  return LIST_OF_OVERWRITING_RELATIONS.includes(relation);
}

// The player ids a host's reopen names, so the relay keeps their seats after a
// restart (R4-m1): every well-formed id in the lists, once each, at most
// MAX_RESEATED_PLAYER_IDS. An id seen again moves to the end, and the newest
// ids are the ones kept, so in a long-lived save the guests seen most
// recently, the ones most likely to come back, are always named (review 6,
// R6-m2). A host passes every id it saw seated (welcome and peer_joined) and
// then the walkers of its world last, so a guest seated just before the
// restart, before its walker reached the save, is named too, and the current
// walkers are never the ones cut.
export function listOfPlayerIdsToReseat(...listOfLists) {
  const seen = new Set();
  for (const list of listOfLists) {
    for (const playerId of list || []) {
      if (typeof playerId !== "string" || !PLAYER_ID_PATTERN.test(playerId)) continue;
      seen.delete(playerId);
      seen.add(playerId);
    }
  }
  return [...seen].slice(-MAX_RESEATED_PLAYER_IDS);
}

const BASE32 = "abcdefghijklmnopqrstuvwxyz234567";

// A random 128-bit id in lowercase base32 (26 letters).
export function newSaveId() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  let bits = 0;
  let value = 0;
  let id = "";
  for (const byte of bytes) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      id += BASE32[(value >>> (bits - 5)) & 31];
      bits -= 5;
    }
  }
  if (bits > 0) id += BASE32[(value << (5 - bits)) & 31];
  return id;
}

// Lowercase hex SHA-256 of a string's UTF-8 bytes, through SubtleCrypto.
export async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function promised(request) {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

export function openSavesDatabase(factory = indexedDB, name = DATABASE_NAME) {
  const request = factory.open(name, DATABASE_VERSION);
  request.onupgradeneeded = () => {
    const db = request.result;
    for (const store of [SAVES, PARTY_COPIES, TOKENS]) {
      if (!db.objectStoreNames.contains(store)) db.createObjectStore(store, { keyPath: "save_id" });
    }
  };
  return promised(request);
}

// <game>-<CODE>-<YYYY-MM-DD>.json
export function exportFileName(game, roomCode, date = new Date()) {
  const day = `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
  return `${game}-${roomCode}-${day}.json`;
}

export class DeviceSaves {
  // game: the game identifier ("quest"); compareCopies(first, second) answers
  // a copy relation ("same", "ancestor", "descendant", "branch",
  // "different_world") — pass `rules` (its compareCopies is the rules export)
  // or, in specs only, `compareCopies`; storage: navigator.storage.
  static async open({ game, rules = null, compareCopies = null, factory = indexedDB, databaseName = DATABASE_NAME,
    storage = (typeof navigator !== "undefined" ? navigator.storage : null) }) {
    const compare = compareCopies || (rules && ((first, second) => rules.compareCopies(first, second)));
    if (!compare) throw new Error("DeviceSaves needs the rules (for _compare_copies)");
    const db = await openSavesDatabase(factory, databaseName);
    return new DeviceSaves({ game, db, compare, storage });
  }

  constructor({ game, db, compare, storage }) {
    this.game = game;
    this.db = db;
    this.compare = compare;
    this.storage = storage;
    this.persistAnswer = null; // true / false once asked, after the first save
    this.hasAskedToPersist = false;
    // Party copies are stored one after another, in the order they arrive.
    this.partyCopyWriting = Promise.resolve();
  }

  close() { this.db.close(); }

  run(storeName, mode, work) {
    return new Promise((resolve, reject) => {
      const transaction = this.db.transaction(storeName, mode);
      const store = transaction.objectStore(storeName);
      let result;
      Promise.resolve(work(store)).then((value) => { result = value; }, reject);
      transaction.oncomplete = () => resolve(result);
      transaction.onerror = () => reject(transaction.error);
      transaction.onabort = () => reject(transaction.error || new Error("transaction aborted"));
    });
  }

  async put(storeName, record) {
    await this.run(storeName, "readwrite", (store) => promised(store.put(record)));
    return record;
  }

  get(storeName, saveId) { return this.run(storeName, "readonly", (store) => promised(store.get(saveId))).then((record) => record || null); }

  all(storeName) { return this.run(storeName, "readonly", (store) => promised(store.getAll())); }

  remove(storeName, saveId) { return this.run(storeName, "readwrite", (store) => promised(store.delete(saveId))); }

  // Writes a save; the first save on this phone asks to keep storage.
  async putSave(record) {
    await this.put(SAVES, record);
    if (!this.hasAskedToPersist) await this.askToPersist();
    return record;
  }

  getSave(saveId) { return this.get(SAVES, saveId); }
  listOfSaves() { return this.all(SAVES); }
  deleteSave(saveId) { return Promise.all([this.remove(SAVES, saveId), this.remove(TOKENS, saveId)]); }
  // Stores a party copy *record* (another host's save this phone holds; kit
  // issue #11 item 3), following "copies never replace each other without a
  // tap": it is written over a stored party copy of its world only when it is
  // the same copy or a descendant of it (isOverwritingRelation), and the
  // stored entry keeps its save_id. A copy older than every stored copy, or a
  // branch of them, is stored under a save_id of its own, so both stay.
  // Answers { outcome, record } with outcome "replaced" (over a stored copy
  // it descends from, its own save_id first), "stored" (a new entry) or
  // "already_have" (the same copy is stored). A replacing copy also takes
  // the place of every other stored copy it descends from. Calls are stored
  // in the order they were made, so a later copy never lands first.
  putPartyCopy(record) {
    const writing = this.partyCopyWriting.then(() => this.storePartyCopy(record));
    this.partyCopyWriting = writing.catch(() => null);
    return writing;
  }

  async storePartyCopy(record) {
    const worldIdentifier = record.save_envelope.world_identifier;
    const listOfStored = (await this.listOfPartyCopies())
      .filter((stored) => stored.save_envelope && stored.save_envelope.world_identifier === worldIdentifier);
    const listOfRelations = [];
    for (const stored of listOfStored) listOfRelations.push({ stored, relation: await this.compare(record.save_envelope, stored.save_envelope) });
    const same = listOfRelations.find(({ relation }) => relation === "same");
    if (same) return { outcome: "already_have", record: same.stored };
    const ownEntry = listOfRelations.find(({ stored }) => stored.save_id === record.save_id);
    const overwritten = (ownEntry && isOverwritingRelation(ownEntry.relation) ? ownEntry : null) ||
      listOfRelations.find(({ relation }) => isOverwritingRelation(relation));
    if (overwritten) {
      const replaced = { ...record, save_id: overwritten.stored.save_id };
      await this.put(PARTY_COPIES, replaced);
      for (const { stored, relation } of listOfRelations) {
        if (stored !== overwritten.stored && relation === "descendant") await this.remove(PARTY_COPIES, stored.save_id);
      }
      return { outcome: "replaced", record: replaced };
    }
    const isSaveIdTaken = Boolean(ownEntry || (await this.getPartyCopy(record.save_id)));
    const entry = isSaveIdTaken ? { ...record, save_id: `${record.save_id}-${newSaveId()}` } : record;
    await this.put(PARTY_COPIES, entry);
    return { outcome: "stored", record: entry };
  }
  getPartyCopy(saveId) { return this.get(PARTY_COPIES, saveId); }
  listOfPartyCopies() { return this.all(PARTY_COPIES); }

  // Merges into this save's tokens record. The record names the player id its
  // seat token was issued to, so a page that opens this save sits down under
  // that id (review 5, R5-1), and every player id the room seated while this
  // phone kept the save, which a reopen after a relay restart names (R4-m1).
  async putTokens(saveId, { reopenToken, seatToken, playerId, listOfSeatedPlayerIds } = {}) {
    const record = (await this.get(TOKENS, saveId)) || { save_id: saveId };
    if (reopenToken !== undefined) record.reopen_token = reopenToken;
    if (seatToken !== undefined) record.seat_token = seatToken;
    if (playerId !== undefined) record.player_id = playerId;
    if (listOfSeatedPlayerIds !== undefined) {
      record.list_of_seated_player_ids = listOfPlayerIdsToReseat(record.list_of_seated_player_ids || [], listOfSeatedPlayerIds);
    }
    return this.put(TOKENS, record);
  }

  // The save this phone keeps of room `code` whose tokens name `playerId`.
  // For a join page that is the world it adopted there when it was promoted
  // (its next promotion continues it, and its reopen token reopens the room
  // once the room has left the relay's memory). For a plain page seated as a
  // guest in its own room and promoted there, it is the browser's own hosted
  // save of the room, which it continues: the room's world descends from it
  // (review 6, R6-n2).
  // A save that moved to a new code (an expired reopen token opened a fresh
  // room) is found under its former codes too, so the invite link it came
  // from still leads to it (review 7, R7-m2). Other-branch entries are never
  // the save a page continues or reopens a room with.
  async findSaveOfPlayerInRoom(code, playerId) {
    for (const record of await this.listOfSaves()) {
      if (record.is_other_branch || !isSaveOfRoom(record, code)) continue;
      const tokens = await this.getTokens(record.save_id);
      if (tokens && tokens.player_id === playerId) return record;
    }
    return null;
  }

  // The saves kept as other branches, the most recently kept first.
  async listOfOtherBranches() {
    const list = (await this.listOfSaves()).filter((record) => record.is_other_branch);
    return list.sort((first, second) => (second.kept_at_unix_ms || 0) - (first.kept_at_unix_ms || 0));
  }

  // Marks a save as an other-branch entry: it stays, listed for the player,
  // and its reopen token is cleared, since the copy in play holds the room.
  async keepAsOtherBranch(saveId, now = Date.now()) {
    const record = await this.getSave(saveId);
    if (!record) return null;
    if (!record.is_other_branch) {
      record.is_other_branch = true;
      record.kept_at_unix_ms = now;
      await this.putSave(record);
    }
    if (await this.getTokens(saveId)) await this.putTokens(saveId, { reopenToken: "" });
    return record;
  }

  // The party copy *saveId* a host declined to play from (the guest
  // reported it as its newest copy and the host kept its own): it moves to
  // the saves as an other-branch entry, listed with the other branches and
  // never reported again, and leaves the party copies. Answers the new save
  // record, or null when no such party copy is stored.
  // The move is one transaction over both stores, queued behind any party
  // copy being stored, so the copy is never in both stores or neither.
  keepPartyCopyAsOtherBranch(saveId, now = Date.now()) {
    const moving = this.partyCopyWriting.then(() => this.movePartyCopyToOtherBranches(saveId, now));
    this.partyCopyWriting = moving.catch(() => null);
    return moving;
  }

  async movePartyCopyToOtherBranches(saveId, now) {
    const record = await new Promise((resolve, reject) => {
      const transaction = this.db.transaction([PARTY_COPIES, SAVES], "readwrite");
      let moved = null;
      const request = transaction.objectStore(PARTY_COPIES).get(saveId);
      request.onsuccess = () => {
        const partyCopy = request.result;
        if (!partyCopy) return;
        moved = { ...partyCopy, save_id: newSaveId(), is_other_branch: true, kept_at_unix_ms: now };
        transaction.objectStore(SAVES).put(moved);
        transaction.objectStore(PARTY_COPIES).delete(saveId);
      };
      transaction.oncomplete = () => resolve(moved);
      transaction.onerror = () => reject(transaction.error);
      transaction.onabort = () => reject(transaction.error || new Error("transaction aborted"));
    });
    if (record && !this.hasAskedToPersist) await this.askToPersist();
    return record;
  }

  // An other-branch entry the player chose to play is an ordinary save again.
  async takeBackFromOtherBranches(saveId) {
    const record = await this.getSave(saveId);
    if (!record || !record.is_other_branch) return record;
    delete record.is_other_branch;
    delete record.kept_at_unix_ms;
    return this.putSave(record);
  }

  // This phone's newest copy of world *worldIdentifier* (most changes, then
  // the latest written) among its saves and the party copies it holds, other
  // branches left out: the copy a joining phone reports (design 5.4; kit
  // issue #11 item 3). It may be a party copy: when the first host leaves and
  // a guest plays on as host, the other guests hold that new host's party
  // copies, newer than the save the first host comes back with. Null when it
  // keeps none.
  async findNewestSaveOfWorld(worldIdentifier) {
    let newest = null;
    for (const record of [...(await this.listOfSaves()), ...(await this.listOfPartyCopies())]) {
      const envelope = record.save_envelope;
      if (record.is_other_branch || !envelope || envelope.world_identifier !== worldIdentifier) continue;
      const best = newest && newest.save_envelope;
      if (!best || envelope.change_count > best.change_count ||
        (envelope.change_count === best.change_count && envelope.written_at_unix_ms > best.written_at_unix_ms)) {
        newest = record;
      }
    }
    return newest;
  }

  // The save or the party copy stored under *saveId* (a page names its party
  // copies `party-...`, never a newSaveId()), with isPartyCopy telling which.
  // Answers { record, isPartyCopy }, or null when neither is stored.
  async findSaveOrPartyCopy(saveId) {
    const save = await this.getSave(saveId);
    if (save) return { record: save, isPartyCopy: false };
    const partyCopy = await this.getPartyCopy(saveId);
    return partyCopy ? { record: partyCopy, isPartyCopy: true } : null;
  }

  // The save a phone promoted in room *code* as *playerId* writes the adopted
  // world *envelope* into. The save it kept from an earlier promotion there
  // is continued only when *envelope* is the same copy or a descendant of it;
  // otherwise that save stays as it was, as an other-branch entry, and the
  // adopted world starts a save of its own (review 7, R7-1). Answers
  // { saveId, outcome } with outcome "continued", "kept_apart" or "new".
  async chooseSaveForAdoptedWorld({ code, playerId, envelope }) {
    const kept = await this.findSaveOfPlayerInRoom(code, playerId);
    if (!kept || !kept.save_envelope || kept.save_envelope.world_identifier !== envelope.world_identifier) {
      return { saveId: newSaveId(), outcome: "new" };
    }
    if (isOverwritingRelation(await this.compare(envelope, kept.save_envelope))) return { saveId: kept.save_id, outcome: "continued" };
    await this.keepAsOtherBranch(kept.save_id);
    return { saveId: newSaveId(), outcome: "kept_apart" };
  }

  // The host tapped "Play from theirs" (design 5.4): the offered copy
  // *envelope* goes into a new save that takes over the tokens of the host's
  // own save *ownSaveId*, and the host's own copy is kept, unchanged, as an
  // other-branch entry. Answers the new save record.
  // *ownSnapshot*, when given, is the host's own copy as it was a moment
  // before (the writer's record fields, as CoalescedSaveWriter's snapshot()
  // answers them): it is written to the host's save first, and when that
  // write is kept apart, the copy kept apart is an other-branch entry too.
  // The tokens are read before that write, because a write kept apart clears
  // the stored save's reopen token: the new save always holds the host's
  // reopen token (kit issue #2, R9-m1). Pass the final copy here rather than
  // writing it before the call.
  async startFromOfferedCopy({ ownSaveId, envelope, roomCode, ownSnapshot = null }) {
    const tokens = ownSaveId ? await this.getTokens(ownSaveId) : null;
    if (ownSaveId && ownSnapshot) {
      const written = await this.writeSnapshot(ownSaveId, ownSnapshot);
      if (written.outcome === "kept_apart") await this.keepAsOtherBranch(written.record.save_id);
    }
    const own = ownSaveId ? await this.getSave(ownSaveId) : null;
    const record = this.newRecord(envelope, { roomCode, listOfFormerRoomCodes: (own && own.list_of_former_room_codes) || [] });
    await this.putSave(record);
    if (tokens) {
      await this.putTokens(record.save_id, {
        reopenToken: tokens.reopen_token, seatToken: tokens.seat_token, playerId: tokens.player_id,
        listOfSeatedPlayerIds: tokens.list_of_seated_player_ids || [],
      });
    }
    if (own) await this.keepAsOtherBranch(ownSaveId);
    return record;
  }

  // Writes the record *snapshot* makes of save *saveId* (mergedSaveRecord)
  // only over the same copy or an ancestor of it. Any other copy (older, a
  // branch, another world) is stored under a new save id as an other-branch
  // entry, and the stored record stays as it was. Answers { outcome, record }
  // with outcome "written" or "kept_apart".
  // The copy a writer writes is the one in play, so it is never an
  // other-branch entry: a write clears the flag, and a copy kept apart goes
  // to a new ordinary save while the stored record it would have replaced is
  // the one kept as an other-branch entry (review 8, R8-m3).
  async writeSnapshot(saveId, snapshot) {
    const stored = await this.getSave(saveId);
    const record = mergedSaveRecord(saveId, stored, snapshot);
    delete record.is_other_branch;
    delete record.kept_at_unix_ms;
    if (!stored || !stored.save_envelope || isOverwritingRelation(await this.compare(record.save_envelope, stored.save_envelope))) {
      await this.putSave(record);
      return { outcome: "written", record };
    }
    const apart = { ...record, save_id: newSaveId() };
    await this.putSave(apart);
    await this.keepAsOtherBranch(saveId);
    return { outcome: "kept_apart", record: apart };
  }

  getTokens(saveId) { return this.get(TOKENS, saveId); }

  async askToPersist() {
    this.hasAskedToPersist = true;
    if (!this.storage || typeof this.storage.persist !== "function") return null;
    try { this.persistAnswer = Boolean(await this.storage.persist()); } catch { this.persistAnswer = false; }
    return this.persistAnswer;
  }

  // A save whose room code, now or before, is `code` (so a phone never imports an old save twice).
  async findSaveByRoomCode(code) {
    const list = await this.listOfSaves();
    return list.find((record) => isSaveOfRoom(record, code)) || null;
  }

  newRecord(envelope, { roomCode = envelope.room_code, listOfFormerRoomCodes = [] } = {}) {
    return { save_id: newSaveId(), room_code: roomCode, list_of_former_room_codes: [...listOfFormerRoomCodes], save_envelope: envelope };
  }

  // The room code changed (a reopen under a new code): keep the old one.
  async moveToRoomCode(saveId, newCode) {
    const record = await this.getSave(saveId);
    if (!record || record.room_code === newCode) return record;
    record.list_of_former_room_codes = listOfFormerRoomCodesWith(record, record.room_code);
    record.room_code = newCode;
    return this.putSave(record);
  }

  // Stores an envelope as a save, following "copies never replace each other
  // without a tap": it overwrites a stored copy of the same world only when it
  // is a Descendant of it, and keeps a Branch or a different world as its own
  // entry. Answers { outcome, record } with outcome "stored", "replaced",
  // "already_have" (same or older than a stored copy).
  async storeEnvelope(envelope, options = {}) {
    for (const record of await this.listOfSaves()) {
      if (record.is_other_branch || record.save_envelope.world_identifier !== envelope.world_identifier) continue;
      const relation = await this.compare(envelope, record.save_envelope);
      if (relation === "same" || relation === "ancestor") return { outcome: "already_have", record };
      if (relation === "descendant") {
        record.save_envelope = envelope;
        if (options.roomCode && options.roomCode !== record.room_code) {
          record.list_of_former_room_codes = listOfFormerRoomCodesWith(record, record.room_code);
          record.room_code = options.roomCode;
        }
        await this.putSave(record);
        return { outcome: "replaced", record };
      }
    }
    const record = this.newRecord(envelope, options);
    await this.putSave(record);
    return { outcome: "stored", record };
  }

  // "Save to file": the envelope alone (no tokens), shared as a file where the
  // share sheet takes files, else downloaded. Runs inside its own tap handler.
  // Answers "shared", "dismissed" or "downloaded".
  async exportToFile(record, { nav = navigator, download = downloadFile, date = new Date() } = {}) {
    const name = exportFileName(this.game, record.room_code, date);
    const text = JSON.stringify(record.save_envelope);
    const file = new File([text], name, { type: "application/json" });
    if (typeof nav.share === "function" && typeof nav.canShare === "function" && nav.canShare({ files: [file] })) {
      try {
        await nav.share({ files: [file], title: name });
        return "shared";
      } catch (error) {
        if (error && error.name === "AbortError") return "dismissed";
      }
    }
    download(file);
    return "downloaded";
  }

  // "Open a save": reads a file, refuses it unless world_sha256 matches
  // world_json, then stores it like any envelope. Answers { outcome, record? }
  // with outcome "refused_unreadable", "refused_sha_mismatch", or a storeEnvelope outcome.
  async importFromFile(file) {
    let envelope;
    try {
      envelope = JSON.parse(await file.text());
    } catch {
      return { outcome: "refused_unreadable" };
    }
    if (!envelope || typeof envelope.world_json !== "string" || typeof envelope.world_sha256 !== "string" || !envelope.world_identifier) {
      return { outcome: "refused_unreadable" };
    }
    if ((await sha256Hex(envelope.world_json)) !== envelope.world_sha256.toLowerCase()) return { outcome: "refused_sha_mismatch" };
    return this.storeEnvelope(envelope);
  }

  // The host's writer for one save (below).
  writerFor(saveId, snapshot, options = {}) {
    return new CoalescedSaveWriter({ deviceSaves: this, saveId, snapshot, ...options });
  }
}

// True when *record* has, or had, room code *code*.
// The record's former room codes with *code* added once. An empty code (a
// save that never had a room) is never recorded, and one an earlier kit
// recorded is dropped, so no save lists "" as a former code.
export function listOfFormerRoomCodesWith(record, code) {
  return [...new Set([...(record.list_of_former_room_codes || []), code])].filter((former) => typeof former === "string" && former !== "");
}

export function isSaveOfRoom(record, code) {
  return record.room_code === code || (record.list_of_former_room_codes || []).includes(code);
}

export function downloadFile(file) {
  const url = URL.createObjectURL(file);
  const link = document.createElement("a");
  link.href = url;
  link.download = file.name;
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

// Writes the host's save after each change, at most once per
// WRITE_AT_MOST_EVERY_MS, and at once when the page is hidden or unloaded.
// snapshot() answers the record fields to write ({ room_code,
// list_of_former_room_codes, save_envelope }), read at write time so the
// newest world goes to disk. Each write keeps every former room code the
// stored record already lists (moveToRoomCode adds them), so a phone always
// recognizes its own old codes.
// Every write goes through DeviceSaves#writeSnapshot, so it lands on the
// stored record only when it is the same copy or a descendant of it. Any
// other copy goes to a new save of its own and the stored record becomes an
// other-branch entry; the writer writes to the new save from then on and calls
// onKeptApart(record, formerSaveId) so the page follows.
// onWritten(record, write) hears each stored write, where write is
// { writeNumber, isAfterPlayerChange }: writeNumber counts this writer's
// writes from 1, and isAfterPlayerChange is true when a changed() call since
// the last write said a player changed the world (changed({ isPlayerChange:
// true })), not the page setting up the world it starts with. With
// onWriteRefused(error, write), a write the device refuses (a full disk, a
// private window's storage) is reported there and its flush answers null;
// play goes on and the next change writes again. Without it the flush
// rejects, as before. A refused write never stops the writes after it.
//
// The record a write stores: the snapshot's fields over the stored record's,
// with list_of_former_room_codes the union of both (plus the stored room code
// when the snapshot names another), never the current code and never "".
export function mergedSaveRecord(saveId, stored, snapshot) {
  const roomCode = snapshot.room_code ?? (stored ? stored.room_code : "");
  const listOfFormer = new Set([...((stored && stored.list_of_former_room_codes) || []), ...(snapshot.list_of_former_room_codes || [])]);
  if (stored && stored.room_code && stored.room_code !== roomCode) listOfFormer.add(stored.room_code);
  listOfFormer.delete(roomCode);
  listOfFormer.delete("");
  return { ...(stored || {}), ...snapshot, save_id: saveId, room_code: roomCode, list_of_former_room_codes: [...listOfFormer] };
}

export class CoalescedSaveWriter {
  constructor({ deviceSaves, saveId, snapshot, intervalMs = WRITE_AT_MOST_EVERY_MS, doc = document, win = window, onKeptApart = null,
    onWritten = null, onWriteRefused = null }) {
    this.deviceSaves = deviceSaves;
    this.onKeptApart = onKeptApart;
    this.onWritten = onWritten;
    this.onWriteRefused = onWriteRefused;
    this.saveId = saveId;
    this.snapshot = snapshot;
    this.intervalMs = intervalMs;
    this.lastWriteAt = -Infinity;
    this.timer = null;
    this.hasUnwrittenChange = false;
    this.hasUnwrittenPlayerChange = false;
    this.writeCount = 0;
    this.writing = Promise.resolve();
    this.onHidden = () => { if (doc.visibilityState === "hidden") this.flush(); };
    this.onPageHide = () => this.flush();
    this.doc = doc;
    this.win = win;
    doc.addEventListener("visibilitychange", this.onHidden);
    win.addEventListener("pagehide", this.onPageHide);
  }

  // Call after each applied action that changed the world; isPlayerChange
  // says a player's action made the change (onWritten reports it).
  changed({ isPlayerChange = false } = {}) {
    this.hasUnwrittenChange = true;
    if (isPlayerChange) this.hasUnwrittenPlayerChange = true;
    if (this.timer) return;
    const wait = Math.max(0, this.lastWriteAt + this.intervalMs - performance.now());
    if (wait === 0) this.flush();
    else this.timer = setTimeout(() => this.flush(), wait);
  }

  // Writes now if anything changed since the last write. Answers when the write is done.
  flush() {
    if (this.timer) { clearTimeout(this.timer); this.timer = null; }
    if (!this.hasUnwrittenChange) return this.writing;
    this.hasUnwrittenChange = false;
    this.lastWriteAt = performance.now();
    this.writeCount += 1;
    const write = { writeNumber: this.writeCount, isAfterPlayerChange: this.hasUnwrittenPlayerChange };
    this.hasUnwrittenPlayerChange = false;
    const snapshot = this.snapshot();
    // An earlier refused write leaves the chain for the next one.
    this.writing = this.writing.catch(() => null).then(async () => {
      const formerSaveId = this.saveId;
      let answer;
      try {
        answer = await this.deviceSaves.writeSnapshot(formerSaveId, snapshot);
      } catch (error) {
        if (!this.onWriteRefused) throw error;
        this.onWriteRefused(error, write);
        return null;
      }
      if (answer.outcome === "kept_apart") {
        this.saveId = answer.record.save_id;
        if (this.onKeptApart) await this.onKeptApart(answer.record, formerSaveId);
      }
      if (this.onWritten) this.onWritten(answer.record, write);
      return answer.record;
    });
    return this.writing;
  }

  stop() {
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    this.doc.removeEventListener("visibilitychange", this.onHidden);
    this.win.removeEventListener("pagehide", this.onPageHide);
  }
}

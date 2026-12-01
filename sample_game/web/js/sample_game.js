// The sample game's page: one room, a walker per phone, a lamp switch.
//
// The host phone runs the rules (wasm), keeps its device save and sends the
// world to guests through the relay; a guest walks its own walker with the
// same rules' step and route exports and sends its feet and its "use" taps to
// the host. Every input goes through the kit's ActionInput, which stamps the
// performance probe; the frame loop answers the stamps after it draws.
import { GAME_CONFIG } from "../game_config.js";
import { loadRules, SAVE_LOADED, ADOPTION_REFUSED, ADOPTED_FROM_PARTY_COPY } from "../kit/rules_loader.js";
import { installPerformanceProbe } from "../kit/performance_probe.js";
import { ActionInput } from "../kit/input/action_input.js";
import { KeyboardDevice, defaultKeyboardBindings } from "../kit/input/keyboard.js";
import { PointerDevice } from "../kit/input/pointer.js";
import { ThumbStick } from "../kit/input/thumb_stick.js";
import { GamepadDevice, defaultGamepadBindings } from "../kit/input/gamepad.js";
import { TiltDevice } from "../kit/input/tilt.js";
import { InvitePanel, joinCodeFromLocation, joinUrl, rememberLastCode, makeQr } from "../kit/invite.js";
import { DeviceSaves, newSaveId, listOfPlayerIdsToReseat } from "../kit/device_saves.js";
import { RelayLink, relayRoutes, SEAT_MOVED_STATUS, WAITING_FOR_HOST_STATUS } from "../kit/relay_link.js";
import { chooseGuestSeat, keepGuestSeat } from "../kit/guest_seat.js";
import { PLAYER_ID_PATTERN } from "../kit/player_id.js";

const ROOM_ROWS = [
  "############",
  "#..........#",
  "#..........#",
  "#...####...#",
  "#..........#",
  "#.....S....#",
  "#..........#",
  "#..........#",
  "#..........#",
  "############",
];
const TILE = 16;
const WORLD_WIDTH = ROOM_ROWS[0].length * TILE;
const WORLD_HEIGHT = ROOM_ROWS.length * TILE;
// The canvas holds the room at 2 device pixels per world pixel; CSS scales it.
const PIXELS_PER_WORLD_PIXEL = 2;
const PLACE_INDEX = 0;
const ROUTE_ARRIVED_WORLD = 1.5;
const TAP_MARKER_MS = 400;
// The host shares its save with the guests this often (design 5.4), and once
// whenever a phone joins, so a promoted guest continues the same world.
const PARTY_COPY_EVERY_MS = 30_000;

// The probe goes in first, so the harness finds it while the rules load.
let rules = null;
const probe = installPerformanceProbe({ memoryBytes: () => (rules ? rules.memoryBytes() : 0) });

const element = (id) => document.getElementById(id);
const canvas = element("room-canvas");
// An opaque, desynchronized canvas: each draw reaches the screen without
// waiting on the page compositor, which keeps input-to-picture time short on
// slow GPUs.
const context = canvas.getContext("2d", { alpha: false, desynchronized: true });
canvas.width = WORLD_WIDTH * PIXELS_PER_WORLD_PIXEL;
canvas.height = WORLD_HEIGHT * PIXELS_PER_WORLD_PIXEL;

// Page point -> world point through the canvas's displayed box.
const view = {
  pageToWorld(pageX, pageY) {
    const box = canvas.getBoundingClientRect();
    return { x: ((pageX - box.left) / box.width) * WORLD_WIDTH, y: ((pageY - box.top) / box.height) * WORLD_HEIGHT };
  },
  worldToPage(worldX, worldY) {
    const box = canvas.getBoundingClientRect();
    return { x: box.left + (worldX / WORLD_WIDTH) * box.width, y: box.top + (worldY / WORLD_HEIGHT) * box.height };
  },
};

function storedValue(key) {
  try { return localStorage.getItem(key); } catch { return null; }
}

function storeValue(key, value) {
  try { localStorage.setItem(key, value); } catch { /* private mode keeps it for this page only */ }
}

function thisPhonesPlayerId() {
  const stored = storedValue(GAME_CONFIG.saveKeys.playerId);
  if (stored && PLAYER_ID_PATTERN.test(stored)) return stored;
  const fresh = `p-${newSaveId().slice(0, 20)}`;
  storeValue(GAME_CONFIG.saveKeys.playerId, fresh);
  return fresh;
}

const state = {
  isReady: false,
  role: null, // "host" | "guest"
  code: "",
  playerId: thisPhonesPlayerId(),
  worldIdentifier: "",
  world: { list_of_walkers: [], lamp_lit: false, use_count: 0 },
  feet: null,
  route: null,
  tapMarker: null,
  isWorldChanged: false,
  isSnapshotOwed: false,
  isWorldDrawPending: true,
  // The canvas is drawn only on a frame where something it shows changed, so a
  // still room costs no raster work and an input finds the next frame free.
  isDrawNeeded: true,
  hasDrawnFirstPlayable: false,
  saveId: null,
  reopenToken: "",
  seatToken: "",
  lastSnapshotAt: -Infinity,
  lastPositionAt: -Infinity,
  isFeetUnsent: false,
  tiltAnswer: "off",
  invite: null,
  welcomeCount: 0,
  // True when the relay's last welcome said this phone proved its seat token.
  isSeatProven: false,
  // The last party_copy envelope of this room's world (guests), and what
  // adopting the room's world answered when this phone was promoted.
  partyCopy: null,
  lastPartyCopyAt: -Infinity,
  adoption: null,
  // True on a page opened from an invite link (?join=CODE): its seat lives in
  // the guest seat store; a plain page keeps its seat with its own save.
  isJoinPage: false,
  // Every player id this phone saw seated in the room (welcome, peer_joined),
  // named in a reopen after a relay restart (R4-m1).
  listOfSeatedPlayerIds: [],
  // True once the relay moved this phone's seat to another tab: the page
  // stops reading input and writing its save, and only shows the notice.
  isStopped: false,
  // On a join page: the world this phone adopted in the invite's room when it
  // was promoted there, with the reopen token it holds ({ record, tokens }),
  // or null. The page reopens the room with it when the relay has no room
  // under the code (review 6, R6-1).
  keptWorldToReopen: null,
};

let input = null;
let link = null;
let deviceSaves = null;
let saveWriter = null;
let lastFrameAt = null;

function setStatus(text) {
  const line = element("status-line");
  if (line.textContent !== text) line.textContent = text;
}

function showRoomStatus() {
  if (!state.code) { setStatus(state.role === "guest" ? "Joining the room" : "Opening a room"); return; }
  setStatus(`Room ${state.code} · ${state.role === "host" ? "hosting" : "guest"} · lamp ${state.world.lamp_lit ? "on" : "off"}`);
}

// --- The world ---

function readWorld() {
  state.isDrawNeeded = true;
  state.world = JSON.parse(rules.worldJson());
  state.isWorldChanged = false;
}

function ownWalker() {
  return state.world.list_of_walkers.find((walker) => walker.player_id === state.playerId) || null;
}

// The host applies an action to its own rules and marks the world for the save and the guests.
function applyOnHost(action) {
  const result = rules.apply(action);
  if (result.accepted) {
    state.isWorldChanged = true;
    if (saveWriter) saveWriter.changed();
  }
  return result;
}

function seatSelfOnHost() {
  applyOnHost({ player_id: state.playerId, act: "stand", feet_x: 0, feet_y: 0 });
  readWorld();
  const walker = ownWalker();
  state.feet = walker ? { x: walker.feet_x, y: walker.feet_y } : { x: 40, y: 42 };
}

function useSwitch() {
  if (state.role === "guest") {
    if (link) link.send("action", { body: JSON.stringify({ act: "use" }) });
    state.world = { ...state.world, lamp_lit: !state.world.lamp_lit, use_count: state.world.use_count + 1 };
    state.isDrawNeeded = true;
  } else {
    applyOnHost({ player_id: state.playerId, act: "use" });
  }
}

// --- The relay ---

function snapshotNow() {
  if (state.role !== "host" || !link) return;
  link.send("snapshot", { body: rules.worldJson() });
  state.lastSnapshotAt = performance.now();
}

function sendPartyCopy() {
  if (state.role !== "host" || !link || !state.code) return;
  link.send("party_copy", { body: JSON.stringify(rules.saveEnvelope(state.code)) });
  state.lastPartyCopyAt = performance.now();
}

// A guest keeps the newest party copy of the room's world, in memory and in
// the party_copies store.
function keepPartyCopy(body) {
  let envelope = null;
  try { envelope = JSON.parse(body); } catch { return; }
  if (!envelope || envelope.world_identifier !== state.worldIdentifier) return;
  state.partyCopy = envelope;
  if (deviceSaves) {
    deviceSaves.putPartyCopy({ save_id: `party-${envelope.world_identifier}`, room_code: state.code, list_of_former_room_codes: [], save_envelope: envelope })
      .catch((error) => console.warn("party copy not stored", error));
  }
}

// This phone hosts a world it did not open: take over the room's world (its
// id and history from the party copy when there is one), start a save of it
// on this phone, and write from then on like any host. Answers whether the
// room's world was adopted; when it was not, the phone holds no world it may
// send as the room's.
//
// The adopted world is kept apart from the browser's own hosted world (R5-1):
// the browser's save pointer (saveKeys.saveId) moves only for a new world or
// "Open a save", and the adopted save's tokens name the player id that holds
// this seat, so the save and the seat token that proves it travel together.
// A later promotion of the same player in the same room continues that save.
// A seat_moved heard during the IndexedDB awaits stops the tab, and the
// adoption then makes no writer (review 6, R6-n1).
async function adoptTheRoomsWorld(envelope) {
  state.role = "host";
  state.adoption = rules.adoptRoomWorld({ worldIdentifier: envelope.world_identifier, worldJson: envelope.body || rules.worldJson(), partyCopy: state.partyCopy });
  if (state.adoption === ADOPTION_REFUSED) return false;
  readWorld();
  state.worldIdentifier = envelope.world_identifier;
  // The old writer stops first: no write of the adopted world reaches the old save.
  if (saveWriter) saveWriter.stop();
  saveWriter = null;
  const code = envelope.code || state.code;
  const kept = await deviceSaves.findSaveOfPlayerInRoom(code, state.playerId);
  if (state.isStopped) return false;
  const isKeptSameWorld = Boolean(kept && kept.save_envelope && kept.save_envelope.world_identifier === envelope.world_identifier);
  state.saveId = isKeptSameWorld ? kept.save_id : newSaveId();
  await deviceSaves.putTokens(state.saveId, { playerId: state.playerId });
  if (state.isStopped) return false;
  saveWriter = deviceSaves.writerFor(state.saveId, saveSnapshot);
  saveWriter.changed();
  element("save-note").textContent = state.adoption === ADOPTED_FROM_PARTY_COPY ? "Continuing from the last shared save" : "";
  return true;
}

// A welcome makes this phone host of a world it did not open when the phone
// came as a guest (a former guest proving its seat in a hostless room) or the
// room's world is not the one this phone saves.
function isHostingSomeoneElsesWorld(envelope, roleBefore) {
  return envelope.role === "host" && (roleBefore === "guest" || envelope.world_identifier !== state.worldIdentifier);
}

// The relay handed this phone the host role at a handoff.
async function becomeHost(envelope) {
  const isAdopted = await adoptTheRoomsWorld(envelope);
  if (state.isStopped) return;
  await keepTokens({ reopenToken: envelope.reopen_token });
  state.isWorldDrawPending = true;
  showRoomStatus();
  if (isAdopted) snapshotNow();
}

function sendHello() {
  if (state.role === "guest") {
    link.send("join", { code: state.code, player_id: state.playerId, seat_token: state.seatToken });
  } else {
    // The players this save holds: on a reopen the relay keeps their seats
    // for the phones that show their seat tokens.
    link.send("open", {
      code: state.code, player_id: state.playerId, world_identifier: state.worldIdentifier,
      reopen_token: state.reopenToken, seat_token: state.seatToken, body: rules.worldJson(),
      list_of_player_ids: listOfPlayerIdsToReseat(state.listOfSeatedPlayerIds, state.world.list_of_walkers.map((walker) => walker.player_id)),
    });
  }
}

// A plain page keeps its tokens with its save, also when it came back as a
// guest (a promoted second window hosts its room meanwhile), so its next open
// proves the seat under the player id the save names. A join page keeps its
// seat in the guest seat store, and with the save it adopted when promoted.
async function keepTokens({ reopenToken, seatToken }) {
  if (reopenToken) state.reopenToken = reopenToken;
  if (seatToken) state.seatToken = seatToken;
  if (deviceSaves && state.saveId && (state.role === "host" || !state.isJoinPage)) {
    await deviceSaves.putTokens(state.saveId, {
      reopenToken: state.reopenToken, seatToken: state.seatToken, playerId: state.playerId, listOfSeatedPlayerIds: state.listOfSeatedPlayerIds,
    });
  }
  if (state.role === "guest" && state.isJoinPage) keepGuestSeat(GAME_CONFIG.game, state.code, { playerId: state.playerId, seatToken: state.seatToken });
}

// The world a join page for room *code* reopens when the room is gone: the
// save this phone adopted there as *playerId* when it was promoted, while it
// holds that room's reopen token. Null otherwise.
async function findKeptWorldToReopen(code, playerId) {
  const record = await deviceSaves.findSaveOfPlayerInRoom(code, playerId);
  if (!record) return null;
  const tokens = await deviceSaves.getTokens(record.save_id);
  return tokens && tokens.reopen_token ? { record, tokens } : null;
}

// The relay has no room under the invite's code, and this phone hosted the
// room's world by promotion before it closed: it loads that save and reopens
// the room as its host, so the world goes on from its newest use count
// (design 5.4 "Opening a save later"; review 6, R6-1). A room the relay holds
// under the code with the same world seats it by the usual rules instead.
function reopenKeptWorld() {
  const kept = state.keptWorldToReopen;
  state.keptWorldToReopen = null;
  if (state.isStopped || rules.loadSave(kept.record.save_envelope) !== SAVE_LOADED) return false;
  state.role = "host";
  state.saveId = kept.record.save_id;
  state.reopenToken = kept.tokens.reopen_token;
  if (kept.tokens.seat_token) state.seatToken = kept.tokens.seat_token;
  state.listOfSeatedPlayerIds = listOfPlayerIdsToReseat(kept.tokens.list_of_seated_player_ids || [], state.listOfSeatedPlayerIds);
  state.worldIdentifier = rules.saveEnvelope(state.code).world_identifier;
  if (saveWriter) saveWriter.stop();
  saveWriter = deviceSaves.writerFor(state.saveId, saveSnapshot);
  seatSelfOnHost();
  saveWriter.changed();
  setStatus(`Reopening room ${state.code}`);
  sendHello();
  return true;
}

function rememberSeatedPlayers(listOfPlayerIds) {
  state.listOfSeatedPlayerIds = listOfPlayerIdsToReseat(state.listOfSeatedPlayerIds, listOfPlayerIds);
}

// The relay moved this phone's seat to another tab (R5-m2): this tab stops its
// save writer and its input and holds no role, so a key press here cannot
// change or save a stale world over the live tab's save.
function stopForSeatMoved() {
  state.isStopped = true;
  state.role = null;
  state.route = null;
  if (saveWriter) saveWriter.stop();
  saveWriter = null;
  setStatus("This game is open in another tab");
}

async function roomCodeArrived(code) {
  const isNewCode = code !== state.code;
  state.code = code;
  rememberLastCode(GAME_CONFIG.game, code);
  if (state.role === "host" && deviceSaves && state.saveId && isNewCode) {
    if (await deviceSaves.getSave(state.saveId)) await deviceSaves.moveToRoomCode(state.saveId, code);
    if (saveWriter) saveWriter.changed();
  }
  renderInvite();
}

function connectRelay() {
  link = new RelayLink(GAME_CONFIG.game, relayRoutes(GAME_CONFIG.game));
  link.onOpen = () => sendHello();
  link.onStatus = (status) => {
    if (status === SEAT_MOVED_STATUS) stopForSeatMoved();
    else if (status === WAITING_FOR_HOST_STATUS) setStatus("Waiting for the host to come back");
    else if (status !== "online") setStatus(`Relay ${status}`);
  };
  // After a relay restart a guest may arrive before its host reopens the room.
  // A join page that keeps the room's world with its reopen token is that
  // host, so it reopens the room at once instead of waiting.
  link.waitForHost({
    isSeatedBefore: () => state.role === "guest" && !state.keptWorldToReopen && (state.welcomeCount > 0 || Boolean(state.seatToken)),
    sendJoin: () => sendHello(),
    waitMs: GAME_CONFIG.waitForHostMs,
  });
  link.on("welcome", async (envelope) => {
    state.welcomeCount += 1;
    // Seated in a live room: from here on the room's world is the newest, and
    // a later promotion continues the kept save with a fresh reopen token.
    state.keptWorldToReopen = null;
    state.isSeatProven = Boolean(envelope.seat_proven);
    rememberSeatedPlayers([state.playerId, ...(envelope.list_of_player_ids || [])]);
    let isWorldOursToSend = true;
    if (isHostingSomeoneElsesWorld(envelope, state.role)) isWorldOursToSend = await adoptTheRoomsWorld(envelope);
    if (state.isStopped) return;
    // A plain page seated as a guest (another phone hosts its room now) leaves
    // its own save as it was: its writer stops without writing the room's world.
    if (envelope.role !== "host" && saveWriter) { saveWriter.stop(); saveWriter = null; }
    state.role = envelope.role === "host" ? "host" : "guest";
    if (state.role === "guest") state.worldIdentifier = envelope.world_identifier || state.worldIdentifier;
    if (state.role === "guest" && envelope.body) {
      rules.loadWorld(envelope.body);
      readWorld();
      if (!state.feet) sendFeet(true);
    }
    await roomCodeArrived(envelope.code);
    await keepTokens({ reopenToken: envelope.reopen_token, seatToken: envelope.seat_token });
    state.isWorldDrawPending = true;
    state.isDrawNeeded = true;
    showRoomStatus();
    if (state.role === "host" && isWorldOursToSend) snapshotNow();
  });
  link.on("role", (envelope) => becomeHost(envelope));
  link.on("party_copy", (envelope) => { if (state.role === "guest") keepPartyCopy(envelope.body); });
  link.on("reopen_token", (envelope) => keepTokens({ reopenToken: envelope.reopen_token }));
  link.on("peer_joined", (envelope) => {
    rememberSeatedPlayers([envelope.player_id, ...(envelope.list_of_player_ids || [])]);
    if (state.role === "host" && deviceSaves && state.saveId) {
      deviceSaves.putTokens(state.saveId, { listOfSeatedPlayerIds: state.listOfSeatedPlayerIds }).catch((error) => console.warn("seated players not kept", error));
    }
    snapshotNow();
    sendPartyCopy();
  });
  link.on("snapshot", (envelope) => {
    if (state.role !== "guest" || !rules.loadWorld(envelope.body)) return;
    readWorld();
    const walker = ownWalker();
    if (!state.feet && walker) state.feet = { x: walker.feet_x, y: walker.feet_y };
    showRoomStatus();
  });
  link.on("position", (envelope) => {
    if (state.role !== "host") return;
    const feet = JSON.parse(envelope.body || "{}");
    applyOnHost({ player_id: envelope.player_id, act: "stand", feet_x: Number(feet.feet_x) || 0, feet_y: Number(feet.feet_y) || 0 });
  });
  link.on("action", (envelope) => {
    if (state.role !== "host") return;
    const action = JSON.parse(envelope.body || "{}");
    if (action.act === "use") applyOnHost({ player_id: envelope.player_id, act: "use" });
  });
  link.on("no_room", () => {
    if (state.role === "guest" && state.keptWorldToReopen && reopenKeptWorld()) return;
    setStatus(`No room ${state.code}; ask for a new invite`);
  });
  link.on("full", () => setStatus("That room is full"));
  link.on("refused", (envelope) => setStatus(`The relay refused: ${envelope.body}`));
  link.connect();
}

function sendFeet(isForced = false) {
  if (!link || state.role !== "guest") return;
  const now = performance.now();
  if (!isForced && now - state.lastPositionAt < GAME_CONFIG.positionEveryMs) { state.isFeetUnsent = true; return; }
  const feet = state.feet || { x: 0, y: 0 };
  link.send("position", { body: JSON.stringify({ feet_x: feet.x, feet_y: feet.y }) });
  state.lastPositionAt = now;
  state.isFeetUnsent = false;
}

// --- Invite ---

function renderInvite() {
  if (!state.code) return;
  state.invite = new InvitePanel({
    code: state.code, url: joinUrl(state.code), title: GAME_CONFIG.inviteTitle, text: GAME_CONFIG.inviteText,
    elements: { codeLabel: element("invite-code"), linkLabel: element("invite-link"), sendButton: element("invite-send"), qrCanvas: element("invite-qr") },
  });
  if (!element("invite-panel").hidden) state.invite.render();
}

function wireInvitePanel() {
  element("invite-button").addEventListener("click", () => {
    const panel = element("invite-panel");
    panel.hidden = !panel.hidden;
    if (!panel.hidden && state.invite) state.invite.render();
  });
  element("invite-close").addEventListener("click", () => { element("invite-panel").hidden = true; });
  element("invite-send").addEventListener("click", async () => {
    if (!state.invite) return;
    const answer = await state.invite.send();
    element("save-note").textContent = answer === "copied" ? "Invite link copied" : answer === "copy_failed" ? "Copy the link above" : "";
  });
}

// --- Device saves ---

function saveSnapshot() {
  return { room_code: state.code, save_envelope: rules.saveEnvelope(state.code) };
}

async function openOrStartHostedWorld() {
  const savedId = storedValue(GAME_CONFIG.saveKeys.saveId);
  const record = savedId ? await deviceSaves.getSave(savedId) : null;
  if (record && rules.loadSave(record.save_envelope) === SAVE_LOADED) {
    state.saveId = record.save_id;
    state.code = record.room_code || "";
    const tokens = await deviceSaves.getTokens(record.save_id);
    state.reopenToken = (tokens && tokens.reopen_token) || "";
    state.seatToken = (tokens && tokens.seat_token) || "";
    // The seat token proves the player id it was issued to (R5-1).
    if (tokens && typeof tokens.player_id === "string" && PLAYER_ID_PATTERN.test(tokens.player_id)) state.playerId = tokens.player_id;
    state.listOfSeatedPlayerIds = listOfPlayerIdsToReseat((tokens && tokens.list_of_seated_player_ids) || []);
  } else {
    rules.newWorld();
    state.saveId = newSaveId();
    storeValue(GAME_CONFIG.saveKeys.saveId, state.saveId);
    await deviceSaves.putTokens(state.saveId, { playerId: state.playerId });
  }
  state.worldIdentifier = rules.saveEnvelope(state.code).world_identifier;
  saveWriter = deviceSaves.writerFor(state.saveId, saveSnapshot);
  seatSelfOnHost();
  saveWriter.changed();
}

function wireSaveButtons() {
  element("save-to-file").addEventListener("click", async () => {
    if (!state.saveId || state.role !== "host") { element("save-note").textContent = "Only the host keeps the save"; return; }
    await saveWriter.flush();
    const answer = await deviceSaves.exportToFile(await deviceSaves.getSave(state.saveId));
    element("save-note").textContent = answer === "dismissed" ? "" : "Save written to a file";
  });
  element("open-save").addEventListener("change", async (event) => {
    const file = event.target.files && event.target.files[0];
    if (!file) return;
    const answer = await deviceSaves.importFromFile(file);
    if (!answer.record) { element("save-note").textContent = "That file is not a save this game can read"; return; }
    storeValue(GAME_CONFIG.saveKeys.saveId, answer.record.save_id);
    location.href = new URL(document.baseURI).pathname;
  });
}

// A check for the playtest: the device save holds this world, and the file
// form of it reads back as the same copy.
async function checkSaveRoundTrip() {
  await saveWriter.flush();
  const record = await deviceSaves.getSave(state.saveId);
  if (!record) return { ok: false, detail: "no device save" };
  const savedWorld = JSON.parse(record.save_envelope.world_json);
  if (savedWorld.use_count !== state.world.use_count || savedWorld.lamp_lit !== state.world.lamp_lit) {
    return { ok: false, detail: `saved use_count ${savedWorld.use_count}, world ${state.world.use_count}` };
  }
  const file = new File([JSON.stringify(record.save_envelope)], "round_trip.json", { type: "application/json" });
  const imported = await deviceSaves.importFromFile(file);
  return { ok: imported.outcome === "already_have", detail: `import answered ${imported.outcome}, room ${record.room_code}` };
}

// A check for the playtest after a handoff: this promoted phone saves the
// room's world (same world id) with the earlier hosting stints plus its own.
async function checkPromotedSave() {
  if (!saveWriter) return { ok: false, detail: "no save writer" };
  await saveWriter.flush();
  const record = await deviceSaves.getSave(state.saveId);
  if (!record) return { ok: false, detail: "no device save" };
  const envelope = record.save_envelope;
  const stintCount = envelope.list_of_hosting_stints.length;
  return {
    ok: envelope.world_identifier === state.worldIdentifier && stintCount >= 2 && state.adoption === ADOPTED_FROM_PARTY_COPY,
    detail: `adoption ${state.adoption}, world ${envelope.world_identifier} (room ${state.worldIdentifier}), ${stintCount} stints, ${envelope.change_count} changes`,
  };
}

// --- Input ---

function wireInput(manifest) {
  input = new ActionInput({ manifest, probe });
  input.addDevice(new KeyboardDevice({ bindings: defaultKeyboardBindings(manifest, GAME_CONFIG.keyboardBindings) }));
  input.addDevice(new PointerDevice({
    canvas, renderer: view, playerFeet: () => state.feet || { x: 0, y: 0 }, actionButton: element("use-button"), buttonAction: "use",
  }));
  input.addDevice(new ThumbStick({ base: element("stick-base"), knob: element("stick-knob"), axis2Action: "move" }));
  input.addDevice(new GamepadDevice({ bindings: defaultGamepadBindings(manifest, GAME_CONFIG.gamepadBindings) }));
  const tilt = input.addDevice(new TiltDevice({
    action: "steer",
    onFallback: (message) => { if (message) element("save-note").textContent = message; },
    onStarted: () => { element("tilt-button").textContent = "Steering by tilting"; },
  }));
  element("tilt-button").addEventListener("click", async () => { state.tiltAnswer = await tilt.requestTilt(); });
}

// --- The frame loop ---

function walkDirection(values) {
  const move = values.move || { x: 0, y: 0 };
  const steer = values.steer || 0;
  let x = move.x + steer;
  let y = move.y;
  if (x !== 0 || y !== 0) { state.route = null; }
  else if (state.route && state.route.length && state.feet) {
    const next = state.route[0];
    x = next.x - state.feet.x;
    y = next.y - state.feet.y;
    if (Math.hypot(x, y) < ROUTE_ARRIVED_WORLD) { state.route.shift(); return walkDirection(values); }
  }
  const length = Math.hypot(x, y);
  return length > 1 ? { x: x / length, y: y / length } : { x, y };
}

function takeTaps(values, now) {
  const listOfTaps = values.walk_to || [];
  if (!listOfTaps.length || !state.feet) return;
  const tap = listOfTaps[listOfTaps.length - 1];
  const column = Math.floor(tap.x / TILE);
  const row = Math.floor(tap.y / TILE);
  state.tapMarker = { x: tap.x, y: tap.y, until: now + TAP_MARKER_MS };
  state.isDrawNeeded = true;
  state.route = rules.route(PLACE_INDEX, state.feet.x, state.feet.y, column, row);
}

function walk(values, elapsedMs) {
  if (!state.feet) return;
  const direction = walkDirection(values);
  if (direction.x === 0 && direction.y === 0) return;
  const stride = (GAME_CONFIG.walkSpeed * elapsedMs) / 1000;
  const step = rules.step(PLACE_INDEX, state.feet.x, state.feet.y, direction.x * stride, direction.y * stride);
  if (step.x === state.feet.x && step.y === state.feet.y) { state.route = null; return; }
  state.feet = { x: step.x, y: step.y };
  state.isDrawNeeded = true;
  if (state.role === "guest") sendFeet();
  else applyOnHost({ player_id: state.playerId, act: "stand", feet_x: step.x, feet_y: step.y });
}

function draw(now) {
  const scale = PIXELS_PER_WORLD_PIXEL;
  const lit = state.world.lamp_lit;
  for (let row = 0; row < ROOM_ROWS.length; row += 1) {
    for (let column = 0; column < ROOM_ROWS[row].length; column += 1) {
      const tile = ROOM_ROWS[row][column];
      context.fillStyle = tile === "#" ? "#3b4256" : tile === "S" ? (lit ? "#7ccf6a" : "#c95a5a") : (lit ? "#f2dc9b" : "#56607a");
      context.fillRect(column * TILE * scale, row * TILE * scale, TILE * scale, TILE * scale);
    }
  }
  for (const walker of state.world.list_of_walkers) {
    const isOwn = walker.player_id === state.playerId;
    const feet = isOwn && state.feet ? state.feet : { x: walker.feet_x, y: walker.feet_y };
    context.fillStyle = isOwn ? "#f3b33d" : "#6fb3e6";
    context.beginPath();
    context.arc(feet.x * scale, (feet.y - 4) * scale, 5 * scale, 0, Math.PI * 2);
    context.fill();
  }
  if (state.feet && !ownWalker()) {
    context.fillStyle = "#f3b33d";
    context.beginPath();
    context.arc(state.feet.x * scale, (state.feet.y - 4) * scale, 5 * scale, 0, Math.PI * 2);
    context.fill();
  }
  if (state.tapMarker && state.tapMarker.until > now) {
    context.strokeStyle = "#ffffff";
    context.lineWidth = scale;
    context.strokeRect((state.tapMarker.x - 4) * scale, (state.tapMarker.y - 4) * scale, 8 * scale, 8 * scale);
  }
}

function frame(now) {
  probe.frameStarted();
  const elapsedMs = lastFrameAt === null ? 0 : Math.min(100, now - lastFrameAt);
  lastFrameAt = now;
  // A tab whose seat moved to another tab only draws (R5-m2).
  const values = state.isStopped ? {} : input.poll().values;
  takeTaps(values, now);
  walk(values, elapsedMs);
  if (values.use && values.use.wasPressed) useSwitch();
  if (state.role !== "guest" && !state.isStopped) rules.advance(elapsedMs);
  if (state.isWorldChanged) {
    readWorld();
    showRoomStatus();
    state.isSnapshotOwed = state.role === "host";
  }
  if (state.isSnapshotOwed && now - state.lastSnapshotAt >= GAME_CONFIG.snapshotEveryMs) { snapshotNow(); state.isSnapshotOwed = false; }
  if (state.role === "host" && state.world.list_of_walkers.length > 1 && now - state.lastPartyCopyAt >= PARTY_COPY_EVERY_MS) sendPartyCopy();
  if (state.isFeetUnsent) sendFeet();
  if (state.tapMarker && state.tapMarker.until <= now) { state.tapMarker = null; state.isDrawNeeded = true; }
  if (state.isDrawNeeded) { draw(now); state.isDrawNeeded = false; }
  input.frameDrawn();
  if (!state.hasDrawnFirstPlayable && state.feet) { probe.firstPlayable(); state.hasDrawnFirstPlayable = true; }
  if (state.isWorldDrawPending && (state.feet || state.role === "guest")) { probe.worldDrawn(); state.isWorldDrawPending = false; }
  probe.frameEnded();
  requestAnimationFrame(frame);
}

// --- Start ---

async function start() {
  rules = await loadRules(GAME_CONFIG.wasmPath, GAME_CONFIG.rulesPrefix);
  wireInput(rules.actionManifest());
  wireInvitePanel();
  wireSaveButtons();
  deviceSaves = await DeviceSaves.open({ game: GAME_CONFIG.game, rules });
  const joinCode = joinCodeFromLocation();
  if (joinCode) {
    state.role = "guest";
    state.isJoinPage = true;
    state.code = joinCode;
    // Every tab of this browser sits in the same seat; a browser that hosts
    // this code joins under a guest id of its own.
    const hostedSaveId = storedValue(GAME_CONFIG.saveKeys.saveId);
    const hostedRecord = hostedSaveId ? await deviceSaves.getSave(hostedSaveId) : null;
    const seat = chooseGuestSeat({
      game: GAME_CONFIG.game, code: joinCode, playerId: state.playerId,
      isHostingCode: Boolean(hostedRecord && hostedRecord.room_code === joinCode), newPlayerId: () => `p-${newSaveId().slice(0, 20)}`,
    });
    state.playerId = seat.playerId;
    state.seatToken = seat.seatToken;
    state.keptWorldToReopen = await findKeptWorldToReopen(joinCode, state.playerId);
  } else {
    state.role = "host";
    await openOrStartHostedWorld();
  }
  state.isReady = true;
  showRoomStatus();
  connectRelay();
  requestAnimationFrame(frame);
}

// What the playtest and the soak read and call; the game never depends on it.
window.sampleGame = {
  get isReady() { return state.isReady; },
  get role() { return state.role; },
  get code() { return state.code; },
  get playerId() { return state.playerId; },
  get feet() { return state.feet && { ...state.feet }; },
  get useCount() { return state.world.use_count; },
  get isLampLit() { return state.world.lamp_lit; },
  get walkerCount() { return state.world.list_of_walkers.length; },
  get isLinkOpen() { return Boolean(link && link.isOpen()); },
  get welcomeCount() { return state.welcomeCount; },
  get isSeatProven() { return state.isSeatProven; },
  get statusText() { return element("status-line").textContent; },
  get tiltAnswer() { return state.tiltAnswer; },
  get saveId() { return state.saveId; },
  get worldIdentifier() { return state.worldIdentifier; },
  get hasPartyCopy() { return Boolean(state.partyCopy); },
  get adoption() { return state.adoption; },
  get isStopped() { return state.isStopped; },
  get isSaveWriting() { return Boolean(saveWriter); },
  get listOfSeatedPlayerIds() { return [...state.listOfSeatedPlayerIds]; },
  get inviteUrl() { return state.invite ? state.invite.url : null; },
  inviteQrModules() { return state.invite ? makeQr(state.invite.url).length : 0; },
  worldToPage(x, y) { return view.worldToPage(x, y); },
  flushSave() { return saveWriter ? saveWriter.flush().then(() => true) : Promise.resolve(false); },
  checkSaveRoundTrip,
  checkPromotedSave,
};

start().catch((error) => {
  setStatus("The room could not load");
  console.error(error);
});

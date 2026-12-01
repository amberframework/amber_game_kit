// Where a joining phone keeps its seat in a room: the player id it sits under
// and the seat token the relay gave it, in localStorage under
// `<game>.guest_seat.<CODE>`. localStorage belongs to the whole browser
// profile, so every tab and window of this browser, and a tab reopened from
// the invite link later, proves the same seat (the relay refuses a seat named
// without its token as `seat_taken`).
//
// A browser that hosts the room itself (its own save is in that room) joins
// under a guest id of its own, made once per code and kept here, so the
// host's second window sits down as a second player instead of naming the
// host's seat. Any other browser joins under its usual player id.
//
// Two tabs of one browser share the seat: the newer one takes it and the
// relay tells the older one `seat_moved` (see relay_link.js).
//
// An entry whose seat token has expired holds a token the relay no longer
// accepts, so reading it drops it: a dead invite then answers "ask for a new
// invite" at once instead of waiting for a host (review 5, R5-n4). The token
// carries its own expiry (Unix seconds before the dot, the relay's
// TokenExpiry), so a relay whose seat_token_lifetime_hours is raised keeps
// the seat here for as long as the relay accepts it (review 6, R6-m1). An
// entry with no readable expiry is kept GUEST_SEAT_LIFETIME_MS from when it
// was kept, the relay's default lifetime.

import { PLAYER_ID_PATTERN } from "./player_id.js";

const CODE_PATTERN = /^[A-Z]{4}$/;
const TOKEN_EXPIRY_PATTERN = /^[1-9][0-9]{0,18}$/;
export const GUEST_SEAT_LIFETIME_MS = 7 * 24 * 60 * 60 * 1000;

// When a relay token (a seat token or a reopen token, both written
// "<expiry unix seconds>.<signature>") stops being good, in milliseconds since
// the epoch, or null when it names no expiry spelled the way the relay writes one.
export function tokenExpiresAtMs(token) {
  if (typeof token !== "string") return null;
  const dot = token.indexOf(".");
  const expiryText = dot < 0 ? "" : token.slice(0, dot);
  return TOKEN_EXPIRY_PATTERN.test(expiryText) ? Number(expiryText) * 1000 : null;
}

export function seatTokenExpiresAtMs(seatToken) {
  return tokenExpiresAtMs(seatToken);
}

function isKeptSeatLive(seat, now) {
  const expiresAtMs = seatTokenExpiresAtMs(seat.seat_token);
  if (expiresAtMs !== null) return now < expiresAtMs;
  return Number(seat.kept_at) > now - GUEST_SEAT_LIFETIME_MS;
}

export function guestSeatKey(game, code) {
  return `${game}.guest_seat.${code}`;
}

function browserStorage() {
  try { return window.localStorage; } catch { return null; }
}

// The seat this browser keeps for room *code*: { playerId, seatToken }, or
// null when it keeps none (or keeps something unreadable).
export function readGuestSeat(game, code, storage = browserStorage(), now = Date.now()) {
  if (!storage || !CODE_PATTERN.test(code)) return null;
  let seat = null;
  try { seat = JSON.parse(storage.getItem(guestSeatKey(game, code)) || "null"); } catch { return null; }
  if (!seat || typeof seat.player_id !== "string" || !PLAYER_ID_PATTERN.test(seat.player_id)) return null;
  if (!isKeptSeatLive(seat, now)) {
    try { storage.removeItem(guestSeatKey(game, code)); } catch { /* left for the next read */ }
    return null;
  }
  return { playerId: seat.player_id, seatToken: typeof seat.seat_token === "string" ? seat.seat_token : "" };
}

// Keeps *playerId* and *seatToken* as this browser's seat in room *code*.
export function keepGuestSeat(game, code, { playerId, seatToken = "" }, storage = browserStorage(), now = Date.now()) {
  if (!storage || !CODE_PATTERN.test(code) || !PLAYER_ID_PATTERN.test(playerId)) return;
  try {
    storage.setItem(guestSeatKey(game, code), JSON.stringify({ player_id: playerId, seat_token: seatToken, kept_at: now }));
  } catch { /* storage full or refused: this page keeps the seat in memory only */ }
}

// The seat a join page for room *code* sits down in: the one this browser
// keeps for that code; else a fresh guest id (newPlayerId()) when this
// browser hosts the code, or the browser's usual player id when it does
// not. The choice is kept at once, so every later tab makes the same one.
export function chooseGuestSeat({ game, code, playerId, isHostingCode, newPlayerId, storage = browserStorage() }) {
  const kept = readGuestSeat(game, code, storage);
  if (kept) return kept;
  const seat = { playerId: isHostingCode ? newPlayerId() : playerId, seatToken: "" };
  keepGuestSeat(game, code, seat, storage);
  return seat;
}

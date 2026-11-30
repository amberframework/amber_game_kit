// Lifted from Woodshop/Quest web/js/peer_motion.js (identical in both, 2026-11-30),
// which keeps the duplicate-sample guard that Saga's copy lacks.

// Smooth walking for the other players.
//
// Each phone sends where it stands at most 6 times a second, and only when
// that changes (plus a keep-alive every 2 s), as a compact array stamped with
// its own clock: [place, x, y, facing letter, moving 1/0, sent at ms]. The
// relay hands each screen one combined update 10 times a second. A screen
// draws each peer a little in the past and slides it between the two samples
// around that moment on the sender's clock, so walking keeps an even pace
// however the updates bunch up on the way.

export const POSITION_SEND_MS = 167;
export const POSITION_KEEPALIVE_MS = 2000;
// One send interval plus one relay tick, plus room for the network to wobble.
export const DRAW_DELAY_MS = 300;
const MAX_SAMPLES = 12;
const SNAP_DISTANCE = 40;
const FACING_BY_LETTER = { u: "up", d: "down", l: "left", r: "right" };

export function encodePosition(place, x, y, facing, moving) {
  return [place, Math.round(x * 10) / 10, Math.round(y * 10) / 10, (facing || "down")[0], moving ? 1 : 0];
}

// Reads the compact array or the older keyed object.
export function decodePosition(value) {
  if (Array.isArray(value)) {
    const [place, x, y, facing, moving, sentAt] = value;
    return { place, x, y, facing: FACING_BY_LETTER[facing] || facing || "down", moving: Boolean(moving), sentAt: typeof sentAt === "number" ? sentAt : null };
  }
  if (value && typeof value === "object") {
    return { place: value.place, x: value.x, y: value.y, facing: FACING_BY_LETTER[value.facing] || value.facing || "down", moving: Boolean(value.moving), sentAt: null };
  }
  return null;
}

// Every [player id, position] in a `peers` update or an older single `peer`.
export function positionsInEnvelope(envelope) {
  let body;
  try { body = JSON.parse(envelope.body); } catch { return []; }
  const list = envelope.kind === "peers" ? Object.entries(body || {}) : [[envelope.player_id, body]];
  return list.map(([id, value]) => [id, decodePosition(value)]).filter(([, position]) => position && Number.isFinite(position.x) && Number.isFinite(position.y));
}

export class PeerMotion {
  constructor(position, receivedAt) {
    this.samples = [];
    this.clockOffset = null;
    this.place = position.place;
    this.x = this.drawX = position.x;
    this.y = this.drawY = position.y;
    this.facing = position.facing;
    this.moving = false;
    this.add(position, receivedAt);
  }

  add(position, receivedAt) {
    const sentAt = position.sentAt ?? receivedAt;
    const newest = this.samples[this.samples.length - 1];
    // The same sample can arrive twice while a direct link takes over from
    // the relay; the second copy changes nothing.
    if (newest && position.sentAt !== null && sentAt === newest.sentAt && position.x === newest.x && position.y === newest.y) return;
    const offset = receivedAt - sentAt;
    // The smallest gap between the two clocks seen lately; it may creep up
    // slowly so one early sample never pins it.
    this.clockOffset = this.clockOffset === null ? offset : Math.min(offset, this.clockOffset + 4);
    const last = this.samples[this.samples.length - 1];
    const sample = { place: position.place, x: position.x, y: position.y, facing: position.facing, moving: position.moving, sentAt };
    if (last) {
      const jumped = sample.place !== last.place || Math.hypot(sample.x - last.x, sample.y - last.y) > SNAP_DISTANCE;
      if (jumped || sentAt <= last.sentAt) {
        this.samples = [];
        if (sentAt <= last.sentAt) this.clockOffset = offset;
      } else if (sentAt - last.sentAt > POSITION_SEND_MS * 2.5) {
        // It stood still until just before this sample: start walking from there.
        this.samples.push({ ...last, moving: false, sentAt: sentAt - POSITION_SEND_MS });
      }
    }
    this.samples.push(sample);
    if (this.samples.length > MAX_SAMPLES) this.samples.splice(0, this.samples.length - MAX_SAMPLES);
    this.x = sample.x;
    this.y = sample.y;
    this.seenAt = receivedAt;
  }

  // Moves drawX and drawY to where the peer was DRAW_DELAY_MS ago.
  advance(now) {
    const samples = this.samples;
    const at = now - this.clockOffset - DRAW_DELAY_MS;
    let earlier = samples[0];
    let later = samples[0];
    if (at >= samples[samples.length - 1].sentAt) {
      earlier = later = samples[samples.length - 1];
    } else {
      for (let index = 1; index < samples.length; index += 1) {
        if (samples[index].sentAt >= at) { earlier = samples[index - 1]; later = samples[index]; break; }
      }
    }
    const span = later.sentAt - earlier.sentAt;
    const share = span > 0 ? Math.min(1, Math.max(0, (at - earlier.sentAt) / span)) : 1;
    this.drawX = earlier.x + (later.x - earlier.x) * share;
    this.drawY = earlier.y + (later.y - earlier.y) * share;
    this.place = later.place;
    this.facing = share < 0.5 ? earlier.facing : later.facing;
    this.moving = earlier !== later ? (earlier.moving || later.moving) && (earlier.x !== later.x || earlier.y !== later.y) : later.moving && now - this.seenAt < POSITION_SEND_MS * 2;
  }
}

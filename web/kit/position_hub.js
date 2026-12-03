// Lifted from Woodshop web/js/main.js rememberPosition / fanOutPositions
// (:580-613) and the host's own position (:834-856).
//
// The host hears every screen's position (over its direct link, or through
// the relay) and passes them on. PositionHub keeps the latest compact
// position of each player as it arrived, so it is passed on unchanged, and
// counts every change, so each direct link gets only the positions that
// changed since its last update, and the relay gets only what it cannot
// have heard itself (positions that came to the host over a direct link).
//
// A host page, at most every POSITION_FANOUT_MS:
//   for (const peerId of direct.listOfOpenPeerIds()) {
//     const update = hub.updateFor(peerId);
//     if (update && !direct.send(peerId, "positions", { kind: "peers", body: JSON.stringify(update) })) continue;
//     hub.sentTo(peerId);
//   }
//   if (hasRelayFedScreens) {
//     const relayed = hub.relayedUpdate(myId);
//     if (!relayed || link.send("relayed_positions", { body: JSON.stringify(relayed) })) hub.relayed();
//   }
// and calls linkOpened / linkClosed as each direct link opens or closes,
// resetRelayed when a new screen is introduced, and forget when a player leaves.
//
// A compact position is an array; its sixth entry (index 5) is the sender's
// clock when it was sent (`sent_at`). A repeat of the same sent_at, heard on a
// second path, is not a change.

export const POSITION_FANOUT_MS = 100;
export const POSITION_SOURCES = Object.freeze(["self", "direct", "relay"]);
const SENT_AT_INDEX = 5;

export class PositionHub {
  constructor() {
    this.entryByPlayerId = new Map(); // id -> { compact, sentAt, source, count }
    this.changeCount = 0;
    this.sentCountByPeer = new Map();
    this.relayedCount = 0;
  }

  // Keeps `compact` (an array) as playerId's latest position; source is
  // "self", "direct" or "relay". -> true when it was a change.
  remember(playerId, compact, source) {
    if (!playerId || !Array.isArray(compact)) return false;
    const sentAt = compact.length > SENT_AT_INDEX ? compact[SENT_AT_INDEX] : null;
    const known = this.entryByPlayerId.get(playerId);
    if (known && sentAt !== null && known.sentAt === sentAt) return false;
    this.changeCount += 1;
    this.entryByPlayerId.set(playerId, { compact, sentAt, source, count: this.changeCount });
    return true;
  }

  // -> { id: compact } for every position that changed since peerId's last
  // update, except peerId's own, or null when there is nothing to send.
  updateFor(peerId) {
    const alreadySent = this.sentCountByPeer.get(peerId) || 0;
    if (alreadySent >= this.changeCount) return null;
    return this.changedSince(alreadySent, (id, entry) => id !== peerId);
  }

  // peerId's update went out (or had nothing in it).
  sentTo(peerId) {
    this.sentCountByPeer.set(peerId, this.changeCount);
  }

  // A fresh link gets every position on its first update.
  linkOpened(peerId) {
    this.sentCountByPeer.set(peerId, 0);
  }

  // That screen is relay-fed again, so the relay gets every position the
  // host heard directly once more.
  linkClosed(peerId) {
    this.sentCountByPeer.delete(peerId);
    this.relayedCount = 0;
  }

  // The player left the room.
  forget(playerId) {
    this.entryByPlayerId.delete(playerId);
  }

  // -> { id: compact } for the positions the host heard over direct links
  // that changed since the last relayed update, the host's own excepted, or null.
  relayedUpdate(hostId) {
    if (this.relayedCount >= this.changeCount) return null;
    return this.changedSince(this.relayedCount, (id, entry) => id !== hostId && entry.source === "direct");
  }

  // The relayed update went out (or had nothing in it).
  relayed() {
    this.relayedCount = this.changeCount;
  }

  // A screen the relay feeds was just introduced: relay everything again.
  resetRelayed() {
    this.relayedCount = 0;
  }

  changedSince(count, isWanted) {
    const update = {};
    let isEmpty = true;
    for (const [id, entry] of this.entryByPlayerId) {
      if (entry.count > count && isWanted(id, entry)) {
        update[id] = entry.compact;
        isEmpty = false;
      }
    }
    return isEmpty ? null : update;
  }
}

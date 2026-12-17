// Lifted from Woodshop web/js/main.js sendSnapshot (:639-670) and the world
// order stamps (:454-464), with Quest's relay milestone hook as a game hook.
//
// The host sends its world two ways: over each open direct link, and to the
// relay, which keeps the latest copy for a handoff and passes it to every
// screen it still feeds (a TV or guest with no open direct link, or one the
// relay says fell back to its WebSocket).
//
// SnapshotPacer decides, for one moment, which of the two sends is due:
// - Direct links get every change, and a heartbeat every SNAPSHOT_HEARTBEAT_MS
//   while the world stands still.
// - The relay gets every change and the heartbeat while any screen is
//   relay-fed ("relay-fed mode"). With every screen on a direct link it gets
//   a changed world at most once every RELAY_BACKUP_EVERY_MS, and never an
//   unchanged one ("backup mode").
// - `isForced` (an action was applied) sends even an unchanged world over
//   direct links and to a relay that feeds screens, and in backup mode skips
//   the pace when the world changed, so the relay copy trails only passive
//   change (growth, countdowns), never an applied action.
// - `isMilestone(previousJson, worldJson)`, the game's hook, compares the
//   relay's last copy with the current world; true skips the backup pace like
//   `isForced` (Quest: a new event, a battle round or phase).
// - `isRelayUrgent` sends to the relay whatever the pace, for when its copy
//   must be fresh now (this phone just became host, a screen just joined,
//   fell back, or lost its direct link).
//
// The page sends what is due, then calls relaySent / directSent for each send
// that went out, so a refused send is tried again on the next decision.
//
// WorldOrder stamps each world the host sends: host term x 1e9 + count, so a
// newer host's worlds always order after an older host's. Worlds can arrive on
// two paths while a direct link opens or closes; a screen keeps the newest
// and drops older ones. A fresh relay connection (a welcome) starts a fresh
// WorldOrder: new WorldOrder(), startTerm(host_tenure), keep(world_order).
// A guest promoted to host compares the world it kept with the one the relay
// hands it in `role`: isKeptNewerThan(envelope.world_order) is true when its
// own world is newer, so it keeps playing that one instead of the relay's.

export const RELAY_BACKUP_EVERY_MS = 1000;
export const SNAPSHOT_HEARTBEAT_MS = 1500;
export const WORLD_ORDER_TERM_SIZE = 1e9;

export class SnapshotPacer {
  constructor({ relayBackupEveryMs = RELAY_BACKUP_EVERY_MS, heartbeatMs = SNAPSHOT_HEARTBEAT_MS, isMilestone = () => false } = {}) {
    this.relayBackupEveryMs = relayBackupEveryMs;
    this.heartbeatMs = heartbeatMs;
    this.isMilestone = isMilestone;
    this.lastRelayWorld = null;
    this.lastRelaySentAt = -Infinity;
    this.lastDirectWorld = null;
    this.lastDirectSentAt = -Infinity;
  }

  // -> { isRelayDue, isDirectDue } for the world `worldJson` at time `now` (ms).
  decide({ worldJson, now, isForced = false, isRelayUrgent = false, hasRelayFedScreens, hasOpenLinks }) {
    const isDirectDue = Boolean(hasOpenLinks) &&
      (isForced || worldJson !== this.lastDirectWorld || now - this.lastDirectSentAt >= this.heartbeatMs);
    let isRelayDue;
    if (isRelayUrgent || hasRelayFedScreens) {
      isRelayDue = isRelayUrgent || isForced || worldJson !== this.lastRelayWorld || now - this.lastRelaySentAt >= this.heartbeatMs;
    } else {
      isRelayDue = worldJson !== this.lastRelayWorld &&
        (isForced || now - this.lastRelaySentAt >= this.relayBackupEveryMs || Boolean(this.isMilestone(this.lastRelayWorld, worldJson)));
    }
    return { isRelayDue, isDirectDue };
  }

  relaySent(worldJson, now) {
    this.lastRelayWorld = worldJson;
    this.lastRelaySentAt = now;
  }

  directSent(worldJson, now) {
    this.lastDirectWorld = worldJson;
    this.lastDirectSentAt = now;
  }
}

export class WorldOrder {
  constructor() {
    this.hostTenure = 0;
    this.worldCount = 0;
    this.keptOrder = 0;
  }

  // Host: a new term (a welcome or role with this host_tenure) restarts the count.
  startTerm(hostTenure) {
    this.hostTenure = hostTenure || 0;
    this.worldCount = 0;
  }

  // Host: the order stamp for the next world it sends.
  next() {
    this.worldCount += 1;
    return this.hostTenure * WORLD_ORDER_TERM_SIZE + this.worldCount;
  }

  // Screen: true for a stamped world older than the newest one kept; an
  // unstamped world (0 or missing) is never older.
  isOlderThanKept(order) {
    return Boolean(order) && order < this.keptOrder;
  }

  // Promoted host: true when the kept world is newer than the stamp `order`
  // (the relay's copy in `role`); an unstamped `order` (0 or missing) is older
  // than any kept stamp, and nothing kept is never newer.
  isKeptNewerThan(order) {
    return this.keptOrder > (order || 0);
  }

  // Screen: remembers the stamp of a world it loaded; an unstamped one changes nothing.
  keep(order) {
    if (order) this.keptOrder = order;
  }

  get kept() { return this.keptOrder; }
}

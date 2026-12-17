import { describe, it, expect } from "./support/runner.js";
import { SnapshotPacer, WorldOrder, RELAY_BACKUP_EVERY_MS, SNAPSHOT_HEARTBEAT_MS, WORLD_ORDER_TERM_SIZE } from "../kit/snapshot_pacer.js";

// Ports Woodshop tooling/snapshot_pace_check.js (27 checks) onto the kit's
// SnapshotPacer and WorldOrder. PacedHost below is the host side of a game
// page wired the way Woodshop's main.js wires it (sendSnapshot, screen_path,
// peer_joined, a link opening or closing, welcome, role), with a recording
// relay, recording direct links and a clock driven by hand, so every rule is
// checked at an exact time.

const HOST_ID = "host-phone";

// A tiny game world: who holds what, plus a counter that passive change moves.
function worldJsonOf(heldByPlayerId, paceProbe = 0) {
  return JSON.stringify({ held_by_player_id: heldByPlayerId, pace_probe: paceProbe });
}

function heldBy(json, playerId) {
  return JSON.parse(json).held_by_player_id[playerId] || null;
}

class PacedHost {
  constructor() {
    this.clock = 100000;
    this.role = "none";
    this.pacer = new SnapshotPacer();
    this.worldOrder = new WorldOrder();
    this.worldJson = worldJsonOf({});
    this.listOfKnownScreens = new Set();
    this.listOfRelayFedScreenIds = new Set();
    this.relayUrgentAtByScreenId = new Map();
    this.listOfOpenIds = new Set();
    this.listOfRelayMessages = [];
    this.listOfDirectWorlds = [];
  }

  // ---- the world ----
  passiveChange() {
    const world = JSON.parse(this.worldJson);
    this.worldJson = worldJsonOf(world.held_by_player_id, world.pace_probe + 1);
  }

  applyUse(playerId) {
    const world = JSON.parse(this.worldJson);
    this.worldJson = worldJsonOf({ ...world.held_by_player_id, [playerId]: "lumber" }, world.pace_probe);
  }

  handleAction(playerId) {
    this.applyUse(playerId);
    this.sendSnapshot(true);
  }

  // ---- screens ----
  hasRelayFedScreens() {
    if (this.listOfRelayFedScreenIds.size > 0) return true;
    for (const id of this.listOfKnownScreens) if (!this.listOfOpenIds.has(id)) return true;
    return false;
  }

  introduceScreen(screenId) {
    if (!screenId || screenId === HOST_ID) return;
    this.listOfKnownScreens.add(screenId);
  }

  // ---- the host's send, as main.js sendSnapshot ----
  sendSnapshot(isForced = false, isRelayUrgent = false) {
    if (this.role !== "host") return;
    const now = this.clock;
    const { isRelayDue, isDirectDue } = this.pacer.decide({
      worldJson: this.worldJson, now, isForced, isRelayUrgent,
      hasRelayFedScreens: this.hasRelayFedScreens(), hasOpenLinks: this.listOfOpenIds.size > 0,
    });
    if (!isRelayDue && !isDirectDue) return;
    const worldOrder = this.worldOrder.next();
    if (isRelayDue) {
      this.listOfRelayMessages.push({ kind: "snapshot", body: this.worldJson, world_order: worldOrder });
      this.pacer.relaySent(this.worldJson, now);
    }
    if (!isDirectDue) return;
    for (const id of this.listOfOpenIds) this.listOfDirectWorlds.push({ id, kind: "world", body: this.worldJson, world_order: worldOrder });
    this.pacer.directSent(this.worldJson, now);
  }

  // ---- relay messages ----
  welcome({ role, host_tenure: hostTenure = 0, world_order: worldOrder = 0, body = "" }) {
    this.closeAll();
    this.listOfKnownScreens.clear();
    this.listOfRelayFedScreenIds.clear();
    this.worldOrder = new WorldOrder();
    this.worldOrder.startTerm(hostTenure);
    this.worldOrder.keep(worldOrder);
    if (role === "host") {
      this.role = "host";
      this.sendSnapshot(true, true);
    } else {
      this.role = "guest";
      if (body) this.receiveWorld(body, worldOrder);
    }
  }

  promote({ host_tenure: hostTenure = 0, world_order: worldOrder = 0, body = "" }) {
    this.worldOrder.startTerm(hostTenure);
    const isOwnWorldNewer = Boolean(this.worldJson) && this.worldOrder.kept > worldOrder;
    if (body && !isOwnWorldNewer) this.worldJson = body;
    this.role = "host";
    this.listOfRelayFedScreenIds.clear();
    this.closeAll();
    this.listOfKnownScreens.clear();
    this.sendSnapshot(true, true);
  }

  peerJoined(playerId) {
    if (this.role === "host") this.introduceScreen(playerId);
    if (this.role === "host") this.sendSnapshot(true, true);
  }

  watcherJoined(playerId) {
    if (this.role === "host") this.introduceScreen(playerId);
  }

  screenPath(playerId, path) {
    if (this.role !== "host" || !playerId) return;
    if (path === "websocket") {
      this.listOfRelayFedScreenIds.add(playerId);
      const lastUrgentAt = this.relayUrgentAtByScreenId.get(playerId);
      if (lastUrgentAt === undefined || this.clock - lastUrgentAt >= RELAY_BACKUP_EVERY_MS) {
        this.relayUrgentAtByScreenId.set(playerId, this.clock);
        this.sendSnapshot(true, true);
      }
    } else {
      this.listOfRelayFedScreenIds.delete(playerId);
    }
  }

  // ---- direct links ----
  linkOpened(peerId) {
    this.listOfOpenIds.add(peerId);
    this.directLinkChanged(peerId, true);
  }

  linkClosed(peerId) {
    this.listOfOpenIds.delete(peerId);
    this.directLinkChanged(peerId, false);
  }

  directLinkChanged(peerId, isOpen) {
    if (this.role !== "host") return;
    if (isOpen) this.listOfDirectWorlds.push({ id: peerId, kind: "world", body: this.worldJson, world_order: this.worldOrder.next() });
    else this.sendSnapshot(true, true);
  }

  closeAll() {
    for (const id of [...this.listOfOpenIds]) this.linkClosed(id);
  }

  receiveWorld(json, order = 0) {
    if (this.worldOrder.isOlderThanKept(order)) return;
    this.worldOrder.keep(order);
    this.worldJson = json;
  }

  receiveDirectWorld(json, order) {
    this.receiveWorld(json, order);
  }

  // ---- what the spec reads ----
  relaySnapshots() { return this.listOfRelayMessages.filter((message) => message.kind === "snapshot"); }
  lastRelaySnapshot() { return this.relaySnapshots().at(-1); }

  // Runs one step and counts the relay snapshots and the direct worlds (one per open link) it sent.
  step(run) {
    const relayBefore = this.relaySnapshots().length;
    const directBefore = this.listOfDirectWorlds.length;
    run();
    return { relay: this.relaySnapshots().length - relayBefore, direct: this.listOfDirectWorlds.length - directBefore };
  }
}

// Runs Woodshop's pacing walk once, in order, and keeps what each check reads.
let observedPacing = null;
function pacingWalk() {
  if (observedPacing) return observedPacing;
  const seen = {};
  const g = new PacedHost();

  // ---- this phone opens a game ----
  let sent = g.step(() => g.welcome({ role: "host", host_tenure: 3 }));
  seen.newHost = { ...sent, order: g.lastRelaySnapshot().world_order };
  seen.joinedSeat = g.step(() => { g.clock += 50; g.peerJoined("guest-a"); });
  g.linkOpened("guest-a");

  // ---- backup mode: every screen on a direct link ----
  seen.backupAfterSecond = g.step(() => { g.clock += 1100; g.passiveChange(); g.sendSnapshot(false); });
  seen.backupPassive300 = g.step(() => { g.clock += 300; g.passiveChange(); g.sendSnapshot(false); });
  sent = g.step(() => { g.clock += 800; g.sendSnapshot(false); });
  seen.backupCatchUp = { ...sent, isCurrent: g.lastRelaySnapshot().body === g.worldJson };
  sent = g.step(() => { g.clock += 200; g.handleAction("guest-a"); });
  seen.backupAction = { ...sent, held: heldBy(g.lastRelaySnapshot().body, "guest-a") };
  sent = g.step(() => { g.clock += 100; g.peerJoined("guest-a"); });
  seen.backupRejoin = { ...sent, isCurrent: g.lastRelaySnapshot().body === g.worldJson };
  seen.backupForceUnchanged = g.step(() => { g.clock += 100; g.sendSnapshot(true); });
  seen.backupHeartbeat = g.step(() => { g.clock += 1600; g.sendSnapshot(false); });

  // ---- relay-fed mode: a TV still on the WebSocket ----
  g.watcherJoined("tv-1");
  seen.fedPassive = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });
  seen.fedUnchanged = g.step(() => { g.clock += 50; g.sendSnapshot(false); });
  seen.fedHeartbeat = g.step(() => { g.clock += 1500; g.sendSnapshot(false); });
  seen.fedForce = g.step(() => { g.clock += 50; g.sendSnapshot(true); });
  g.linkOpened("tv-1");
  seen.tvLinkOpen = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });

  // ---- a guest the relay says fell back, while this phone sees its link open ----
  sent = g.step(() => { g.clock += 50; g.screenPath("guest-a", "websocket"); });
  seen.pathWebsocket = { ...sent, isCurrent: g.lastRelaySnapshot().body === g.worldJson };
  seen.pathFed = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });
  g.screenPath("guest-a", "direct");
  seen.pathDirect = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });
  seen.pathFlap = g.step(() => { g.clock += 50; g.screenPath("guest-a", "websocket"); });
  seen.pathFlapFed = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });
  seen.pathOtherScreen = g.step(() => { g.clock += 10; g.screenPath("tv-1", "websocket"); });
  g.screenPath("guest-a", "direct");
  g.screenPath("tv-1", "direct");
  seen.pathSecondLater = g.step(() => { g.clock += 1000; g.screenPath("guest-a", "websocket"); });
  g.screenPath("guest-a", "direct");
  seen.pathBothDirect = g.step(() => { g.clock += 50; g.passiveChange(); g.sendSnapshot(false); });

  // ---- a direct link closes ----
  sent = g.step(() => { g.clock += 50; g.linkClosed("guest-a"); });
  seen.linkClosed = { ...sent, isCurrent: g.lastRelaySnapshot().body === g.worldJson };

  // ---- promotion: the relay's backup trails what the old host sent this phone ----
  const worldWithoutLumber = g.worldJson;
  g.applyUse(HOST_ID);
  const worldWithLumber = g.worldJson;
  seen.setup = { withLumber: heldBy(worldWithLumber, HOST_ID), withoutLumber: heldBy(worldWithoutLumber, HOST_ID) };
  g.welcome({ role: "guest", host_tenure: 4, world_order: 4 * WORLD_ORDER_TERM_SIZE + 10, body: worldWithoutLumber });
  g.listOfOpenIds.add("old-host");
  g.receiveDirectWorld(worldWithLumber, 4 * WORLD_ORDER_TERM_SIZE + 12);
  const relayBeforeRole = g.listOfRelayMessages.length;
  g.clock += 50;
  g.promote({ host_tenure: 5, world_order: 4 * WORLD_ORDER_TERM_SIZE + 10, body: worldWithoutLumber });
  const listOfSnapshotsAfterRole = g.listOfRelayMessages.slice(relayBeforeRole).filter((message) => message.kind === "snapshot");
  seen.promotedKeepsOwn = { role: g.role, held: heldBy(g.worldJson, HOST_ID) };
  seen.promotionSends = listOfSnapshotsAfterRole.map((message) => ({ order: message.world_order, held: heldBy(message.body, HOST_ID) }));
  g.welcome({ role: "guest", host_tenure: 6, world_order: 6 * WORLD_ORDER_TERM_SIZE + 3, body: worldWithLumber });
  g.clock += 50;
  g.promote({ host_tenure: 7, world_order: 6 * WORLD_ORDER_TERM_SIZE + 9, body: worldWithoutLumber });
  seen.promotedLoadsRelay = { held: heldBy(g.worldJson, HOST_ID), order: g.lastRelaySnapshot().world_order };

  observedPacing = seen;
  return seen;
}

describe("snapshot_pacer (Woodshop snapshot_pace_check)", () => {
  describe("a new host", () => {
    it("sends the relay its world at once, stamped in its term", () => {
      const { relay, order } = pacingWalk().newHost;
      expect(relay).toBe(1);
      expect(order).toBeGreaterThan(3 * WORLD_ORDER_TERM_SIZE);
    });
    it("gets the relay a fresh world at once when a seat joins, although nothing changed", () => {
      expect(pacingWalk().joinedSeat.relay).toBe(1);
    });
  });

  describe("backup mode (every screen on a direct link)", () => {
    it("sends a change more than a second after the last relay send to the relay and the link", () => {
      expect(pacingWalk().backupAfterSecond).toEqual({ relay: 1, direct: 1 });
    });
    it("sends a passive change 300 ms after a backup over the link, not the relay", () => {
      expect(pacingWalk().backupPassive300).toEqual({ relay: 0, direct: 1 });
    });
    it("gets the relay that change once a second has passed", () => {
      const seen = pacingWalk().backupCatchUp;
      expect([seen.relay, seen.isCurrent]).toEqual([1, true]);
    });
    it("sends an applied action to the relay at once, 200 ms after the last backup", () => {
      const seen = pacingWalk().backupAction;
      expect([seen.relay, seen.held]).toEqual([1, "lumber"]);
    });
    it("gets the relay the world at once when a seat rejoins while its link still looks open, 100 ms after the last send and unchanged", () => {
      const seen = pacingWalk().backupRejoin;
      expect([seen.relay, seen.isCurrent]).toEqual([1, true]);
    });
    it("sends a forced unchanged world over the link only", () => {
      expect(pacingWalk().backupForceUnchanged).toEqual({ relay: 0, direct: 1 });
    });
    it("never sends an unchanged world to the relay, and gives the link its heartbeat", () => {
      expect(pacingWalk().backupHeartbeat).toEqual({ relay: 0, direct: 1 });
    });
  });

  describe("relay-fed mode (a TV still on the WebSocket)", () => {
    it("gets the relay a passive change 50 ms after the last send", () => {
      expect(pacingWalk().fedPassive.relay).toBe(1);
    });
    it("holds an unchanged world for the heartbeat", () => {
      expect(pacingWalk().fedUnchanged.relay).toBe(0);
    });
    it("sends the 1.5 s heartbeat to the relay", () => {
      expect(pacingWalk().fedHeartbeat.relay).toBe(1);
    });
    it("sends the relay even an unchanged world when forced", () => {
      expect(pacingWalk().fedForce.relay).toBe(1);
    });
    it("is back in backup mode once the TV's link opens", () => {
      expect(pacingWalk().tvLinkOpen).toEqual({ relay: 0, direct: 2 });
    });
  });

  describe("a screen the relay says fell back (screen_path), while this phone sees its link open", () => {
    it("a screen_path websocket gets the relay a fresh world at once", () => {
      const seen = pacingWalk().pathWebsocket;
      expect([seen.relay, seen.isCurrent]).toEqual([1, true]);
    });
    it("every change goes to the relay while it feeds that guest", () => {
      expect(pacingWalk().pathFed.relay).toBe(1);
    });
    it("a screen_path direct puts the host back in backup mode", () => {
      expect(pacingWalk().pathDirect.relay).toBe(0);
    });
    it("a second screen_path websocket from the same screen within a second makes no urgent send", () => {
      expect(pacingWalk().pathFlap.relay).toBe(0);
    });
    it("that screen is still relay-fed, so the next change goes to the relay", () => {
      expect(pacingWalk().pathFlapFed.relay).toBe(1);
    });
    it("a screen_path websocket from another screen in that second still sends at once", () => {
      expect(pacingWalk().pathOtherScreen.relay).toBe(1);
    });
    it("a second later the same screen's screen_path websocket sends at once again", () => {
      expect(pacingWalk().pathSecondLater.relay).toBe(1);
    });
    it("with both back on direct the host is in backup mode again", () => {
      expect(pacingWalk().pathBothDirect.relay).toBe(0);
    });
  });

  describe("a direct link closes", () => {
    it("gets the relay the current world at once", () => {
      const seen = pacingWalk().linkClosed;
      expect([seen.relay, seen.isCurrent]).toEqual([1, true]);
    });
  });

  describe("promotion (the relay's backup trails what the old host sent this phone)", () => {
    it("setup: this phone holds lumber only in the newer world", () => {
      expect(pacingWalk().setup).toEqual({ withLumber: "lumber", withoutLumber: null });
    });
    it("a promoted host keeps its own world when it is newer than the relay's", () => {
      expect(pacingWalk().promotedKeepsOwn).toEqual({ role: "host", held: "lumber" });
    });
    it("every send on promotion, the one closing the old link sets off included, carries the new term and the kept world", () => {
      const list = pacingWalk().promotionSends;
      expect(list.length).toBeGreaterThan(0);
      expect(list.every((message) => message.order > 5 * WORLD_ORDER_TERM_SIZE && message.held === "lumber")).toBe(true);
    });
    it("a promoted host loads the relay's world when it is the newer one", () => {
      const seen = pacingWalk().promotedLoadsRelay;
      expect(seen.held).toBeNull();
      expect(seen.order).toBeGreaterThan(7 * WORLD_ORDER_TERM_SIZE);
    });
  });
});

describe("SnapshotPacer on its own", () => {
  it("uses Woodshop's paces: a relay backup at most every 1000 ms and a 1500 ms heartbeat", () => {
    expect([RELAY_BACKUP_EVERY_MS, SNAPSHOT_HEARTBEAT_MS]).toEqual([1000, 1500]);
  });

  it("sends nothing over direct links while no link is open", () => {
    const pacer = new SnapshotPacer();
    expect(pacer.decide({ worldJson: "{}", now: 0, isForced: true, hasRelayFedScreens: false, hasOpenLinks: false }).isDirectDue).toBe(false);
  });

  it("a milestone the game names skips the backup pace like an applied action", () => {
    const listOfCalls = [];
    const pacer = new SnapshotPacer({
      isMilestone: (previousJson, worldJson) => {
        listOfCalls.push([previousJson, worldJson]);
        return JSON.parse(worldJson).round !== JSON.parse(previousJson).round;
      },
    });
    pacer.relaySent(JSON.stringify({ round: 1, seconds_left: 30 }), 1000);
    const countdown = pacer.decide({ worldJson: JSON.stringify({ round: 1, seconds_left: 29 }), now: 1200, hasRelayFedScreens: false, hasOpenLinks: true });
    const nextRound = pacer.decide({ worldJson: JSON.stringify({ round: 2, seconds_left: 30 }), now: 1200, hasRelayFedScreens: false, hasOpenLinks: true });
    expect([countdown.isRelayDue, nextRound.isRelayDue]).toEqual([false, true]);
    expect(listOfCalls[0][0]).toBe(JSON.stringify({ round: 1, seconds_left: 30 }));
  });

  it("never asks about a milestone for a world the relay already has", () => {
    let callCount = 0;
    const pacer = new SnapshotPacer({ isMilestone: () => { callCount += 1; return true; } });
    pacer.relaySent("{}", 0);
    expect(pacer.decide({ worldJson: "{}", now: 10, hasRelayFedScreens: false, hasOpenLinks: true }).isRelayDue).toBe(false);
    expect(callCount).toBe(0);
  });

  it("takes its paces from the constructor", () => {
    const pacer = new SnapshotPacer({ relayBackupEveryMs: 200, heartbeatMs: 300 });
    pacer.relaySent("a", 0);
    pacer.directSent("a", 0);
    expect(pacer.decide({ worldJson: "b", now: 250, hasRelayFedScreens: false, hasOpenLinks: true })).toEqual({ isRelayDue: true, isDirectDue: true });
    expect(pacer.decide({ worldJson: "a", now: 250, hasRelayFedScreens: false, hasOpenLinks: true })).toEqual({ isRelayDue: false, isDirectDue: false });
    expect(pacer.decide({ worldJson: "a", now: 300, hasRelayFedScreens: true, hasOpenLinks: true })).toEqual({ isRelayDue: true, isDirectDue: true });
  });

  it("a refused send (no relaySent) is due again on the next decision", () => {
    const pacer = new SnapshotPacer();
    pacer.relaySent("a", 0);
    expect(pacer.decide({ worldJson: "b", now: 1000, hasRelayFedScreens: false, hasOpenLinks: false }).isRelayDue).toBe(true);
    expect(pacer.decide({ worldJson: "b", now: 1001, hasRelayFedScreens: false, hasOpenLinks: false }).isRelayDue).toBe(true);
  });
});

describe("WorldOrder", () => {
  it("stamps host term x 1e9 + count, restarting the count each term", () => {
    const order = new WorldOrder();
    order.startTerm(2);
    expect([order.next(), order.next()]).toEqual([2e9 + 1, 2e9 + 2]);
    order.startTerm(3);
    expect(order.next()).toBe(3e9 + 1);
  });

  it("drops a world older than the newest kept, and keeps a newer one", () => {
    const order = new WorldOrder();
    order.keep(4e9 + 12);
    expect([order.isOlderThanKept(4e9 + 10), order.isOlderThanKept(4e9 + 12), order.isOlderThanKept(5e9 + 1)]).toEqual([true, false, false]);
    order.keep(5e9 + 1);
    expect(order.kept).toBe(5e9 + 1);
  });

  it("never drops an unstamped world, and an unstamped world changes nothing kept", () => {
    const order = new WorldOrder();
    order.keep(7);
    expect([order.isOlderThanKept(0), order.isOlderThanKept(undefined)]).toEqual([false, false]);
    order.keep(0);
    expect(order.kept).toBe(7);
  });

  it("isKeptNewerThan: true one stamp past the relay's, false at the same stamp and one below (kit#8)", () => {
    const order = new WorldOrder();
    order.keep(4e9 + 12);
    expect([order.isKeptNewerThan(4e9 + 11), order.isKeptNewerThan(4e9 + 12), order.isKeptNewerThan(4e9 + 13)]).toEqual([true, false, false]);
    expect(order.isKeptNewerThan(5e9 + 1)).toBe(false);
  });

  it("isKeptNewerThan: an unstamped relay world is older than any kept stamp, and nothing kept is never newer", () => {
    const order = new WorldOrder();
    expect([order.isKeptNewerThan(0), order.isKeptNewerThan(undefined), order.isKeptNewerThan(1)]).toEqual([false, false, false]);
    order.keep(1);
    expect([order.isKeptNewerThan(0), order.isKeptNewerThan(undefined), order.isKeptNewerThan(1)]).toEqual([true, true, false]);
  });

  it("a new term keeps the newest order kept, so a promoted host can compare it with the relay's", () => {
    const order = new WorldOrder();
    order.keep(4e9 + 12);
    order.startTerm(5);
    expect(order.kept).toBe(4e9 + 12);
  });
});

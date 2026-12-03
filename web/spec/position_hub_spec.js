import { describe, it, expect } from "./support/runner.js";
import { PositionHub, POSITION_FANOUT_MS } from "../kit/position_hub.js";

// PositionHub keeps the host's latest compact position per player and hands
// each direct link, and the relay, only what changed (Woodshop main.js
// rememberPosition / fanOutPositions / sharePosition).

// A compact position as Woodshop encodes it: place, x, y, facing, moving, sent_at.
const at = (x, sentAt) => [0, x, 10, 1, 1, sentAt];

// One fan-out pass, written the way a host page runs it (the module comment).
function fanOut(hub, { listOfOpenPeerIds, hostId, hasRelayFedScreens, sendDirect = () => true, sendRelay = () => true }) {
  const sentByPeer = {};
  for (const peerId of listOfOpenPeerIds) {
    const update = hub.updateFor(peerId);
    if (update && !sendDirect(peerId, update)) continue;
    if (update) sentByPeer[peerId] = update;
    hub.sentTo(peerId);
  }
  let relayed = null;
  if (hasRelayFedScreens) {
    const update = hub.relayedUpdate(hostId);
    if (!update || sendRelay(update)) {
      relayed = update;
      hub.relayed();
    }
  }
  return { sentByPeer, relayed };
}

describe("position_hub", () => {
  it("fans out at most every 100 ms, as Woodshop does", () => {
    expect(POSITION_FANOUT_MS).toBe(100);
  });

  describe("remember", () => {
    it("keeps the compact position as it arrived", () => {
      const hub = new PositionHub();
      const compact = at(5, 100);
      expect(hub.remember("guest-a", compact, "direct")).toBe(true);
      hub.linkOpened("guest-b");
      expect(hub.updateFor("guest-b")["guest-a"]).toBe(compact);
    });

    it("skips a repeat of the same sent_at, heard on a second path", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(5, 100), "direct");
      expect(hub.remember("guest-a", at(5, 100), "relay")).toBe(false);
      hub.linkOpened("guest-b");
      hub.updateFor("guest-b");
      hub.sentTo("guest-b");
      expect(hub.updateFor("guest-b")).toBeNull();
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(5, 100) });
    });

    it("keeps a position with no sent_at every time", () => {
      const hub = new PositionHub();
      expect(hub.remember("guest-a", [0, 5, 10, 1, 0], "relay")).toBe(true);
      expect(hub.remember("guest-a", [0, 5, 10, 1, 0], "relay")).toBe(true);
    });

    it("ignores anything that is not a compact array", () => {
      const hub = new PositionHub();
      expect([hub.remember("guest-a", { x: 1 }, "direct"), hub.remember("", at(1, 1), "direct")]).toEqual([false, false]);
      hub.linkOpened("guest-b");
      expect(hub.updateFor("guest-b")).toBeNull();
    });
  });

  describe("updates for each direct link", () => {
    it("a fresh link gets every position but its own screen's", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.remember("guest-a", at(2, 20), "direct");
      hub.remember("guest-b", at(3, 30), "relay");
      hub.linkOpened("guest-a");
      expect(hub.updateFor("guest-a")).toEqual({ host: at(1, 10), "guest-b": at(3, 30) });
    });

    it("then only the positions that changed since its last update", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.remember("guest-b", at(3, 30), "direct");
      hub.linkOpened("guest-a");
      fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false });
      hub.remember("guest-b", at(4, 40), "direct");
      expect(hub.updateFor("guest-a")).toEqual({ "guest-b": at(4, 40) });
    });

    it("returns null when nothing changed, or only that screen's own position did", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.linkOpened("guest-a");
      fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false });
      expect(hub.updateFor("guest-a")).toBeNull();
      hub.remember("guest-a", at(9, 90), "direct");
      expect(hub.updateFor("guest-a")).toBeNull();
    });

    it("a link whose send was refused gets the same positions on the next pass", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.linkOpened("guest-a");
      const refused = fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false, sendDirect: () => false });
      expect(refused.sentByPeer).toEqual({});
      const next = fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false });
      expect(next.sentByPeer).toEqual({ "guest-a": { host: at(1, 10) } });
    });

    it("each link keeps its own place: a link that opened later still gets everything", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.linkOpened("guest-a");
      fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false });
      hub.remember("guest-a", at(2, 20), "direct");
      hub.linkOpened("tv-1");
      const pass = fanOut(hub, { listOfOpenPeerIds: ["guest-a", "tv-1"], hostId: "host", hasRelayFedScreens: false });
      expect(pass.sentByPeer).toEqual({ "tv-1": { host: at(1, 10), "guest-a": at(2, 20) } });
    });

    it("a reopened link starts over and gets every position again", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.linkOpened("guest-a");
      fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: false });
      hub.linkClosed("guest-a");
      hub.linkOpened("guest-a");
      expect(hub.updateFor("guest-a")).toEqual({ host: at(1, 10) });
    });

    it("a player who left is no longer passed on", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.remember("guest-b", at(3, 30), "direct");
      hub.forget("guest-b");
      hub.linkOpened("guest-a");
      expect(hub.updateFor("guest-a")).toEqual({ host: at(1, 10) });
    });
  });

  describe("updates for the relay", () => {
    it("carry only positions the host heard over direct links, never its own or relay ones", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.remember("guest-a", at(2, 20), "direct");
      hub.remember("guest-b", at(3, 30), "relay");
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(2, 20) });
    });

    it("then only what changed since the last relayed update", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(2, 20), "direct");
      hub.remember("guest-c", at(5, 50), "direct");
      expect(fanOut(hub, { listOfOpenPeerIds: [], hostId: "host", hasRelayFedScreens: true }).relayed).toEqual({ "guest-a": at(2, 20), "guest-c": at(5, 50) });
      hub.remember("guest-a", at(3, 21), "direct");
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(3, 21) });
      hub.relayed();
      expect(hub.relayedUpdate("host")).toBeNull();
    });

    it("returns null when the only changes were the host's own or came through the relay", () => {
      const hub = new PositionHub();
      hub.remember("host", at(1, 10), "self");
      hub.remember("guest-b", at(3, 30), "relay");
      expect(hub.relayedUpdate("host")).toBeNull();
    });

    it("a refused relay send is tried again on the next pass", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(2, 20), "direct");
      fanOut(hub, { listOfOpenPeerIds: [], hostId: "host", hasRelayFedScreens: true, sendRelay: () => false });
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(2, 20) });
    });

    it("a closed link relays every direct position again, since that screen is relay-fed now", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(2, 20), "direct");
      hub.remember("guest-c", at(5, 50), "direct");
      hub.linkOpened("guest-a");
      fanOut(hub, { listOfOpenPeerIds: ["guest-a"], hostId: "host", hasRelayFedScreens: true });
      hub.linkClosed("guest-a");
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(2, 20), "guest-c": at(5, 50) });
    });

    it("resetRelayed (a new screen was introduced) relays every direct position again", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(2, 20), "direct");
      hub.relayedUpdate("host");
      hub.relayed();
      hub.resetRelayed();
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(2, 20) });
    });

    it("a position first heard through the relay and then over a link is relayed with its newer source", () => {
      const hub = new PositionHub();
      hub.remember("guest-a", at(2, 20), "relay");
      hub.remember("guest-a", at(2, 21), "direct");
      expect(hub.relayedUpdate("host")).toEqual({ "guest-a": at(2, 21) });
    });
  });
});

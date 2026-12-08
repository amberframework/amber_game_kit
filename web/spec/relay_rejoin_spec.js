import { describe, it, expect, wait } from "./support/runner.js";
import { RelayLink, SEAT_MOVED_STATUS, WAITING_FOR_HOST_STATUS, AWAY_IN_BACK_FORWARD_CACHE_STATUS } from "../kit/relay_link.js";
import { chooseGuestSeat, keepGuestSeat, readGuestSeat, guestSeatKey, seatTokenExpiresAtMs, GUEST_SEAT_LIFETIME_MS } from "../kit/guest_seat.js";

// A WebSocket stand-in: opens on the next tick, records what the page sends,
// and lets the spec deliver relay messages and closes.
class FakeSocket {
  static list = [];

  constructor(url) {
    this.url = url;
    this.readyState = 0;
    this.listOfSent = [];
    this.listenersByType = {};
    FakeSocket.list.push(this);
    setTimeout(() => { this.readyState = 1; this.fire("open", {}); }, 0);
  }

  addEventListener(type, listener) { (this.listenersByType[type] ||= []).push(listener); }
  fire(type, event) { for (const listener of this.listenersByType[type] || []) listener(event); }
  send(text) { this.listOfSent.push(JSON.parse(text)); }
  close() { if (this.readyState === 3) return; this.readyState = 3; this.fire("close", {}); }
  deliver(envelope) { this.fire("message", { data: JSON.stringify(envelope) }); }
}

function memoryStorage() {
  const valueByKey = new Map();
  return {
    getItem: (key) => (valueByKey.has(key) ? valueByKey.get(key) : null),
    setItem: (key, value) => valueByKey.set(key, String(value)),
    removeItem: (key) => valueByKey.delete(key),
  };
}

async function openLink(options = {}) {
  FakeSocket.list = [];
  const link = new RelayLink("sample_game", "ws://relay.test/sample_game/ws", { webSocketClass: FakeSocket, ...options });
  const listOfStatuses = [];
  link.onStatus = (status) => listOfStatuses.push(status);
  link.connect();
  await wait(5);
  return { link, listOfStatuses, socket: FakeSocket.list[0] };
}

describe("guest_seat (review 4, R4-1)", () => {
  it("a browser that does not host the code joins under its usual id, and every later tab finds the same seat", () => {
    const storage = memoryStorage();
    const first = chooseGuestSeat({ game: "sample_game", code: "BCDF", playerId: "p-phone", isHostingCode: false, newPlayerId: () => "p-fresh", storage });
    expect(first).toEqual({ playerId: "p-phone", seatToken: "" });
    keepGuestSeat("sample_game", "BCDF", { playerId: "p-phone", seatToken: "9999999999.abc" }, storage);
    const reopened = chooseGuestSeat({ game: "sample_game", code: "BCDF", playerId: "p-phone", isHostingCode: false, newPlayerId: () => "p-fresh", storage });
    expect(reopened).toEqual({ playerId: "p-phone", seatToken: "9999999999.abc" });
    const kept = JSON.parse(storage.getItem(guestSeatKey("sample_game", "BCDF")));
    expect([kept.player_id, kept.seat_token, typeof kept.kept_at]).toEqual(["p-phone", "9999999999.abc", "number"]);
  });

  it("a browser that hosts the code joins under a guest id of its own, kept per code", () => {
    const storage = memoryStorage();
    let count = 0;
    const newPlayerId = () => `p-guest-${(count += 1)}`;
    const second = chooseGuestSeat({ game: "sample_game", code: "BCDF", playerId: "p-host", isHostingCode: true, newPlayerId, storage });
    expect(second.playerId).toBe("p-guest-1");
    const third = chooseGuestSeat({ game: "sample_game", code: "BCDF", playerId: "p-host", isHostingCode: true, newPlayerId, storage });
    expect(third.playerId).toBe("p-guest-1");
    const otherRoom = chooseGuestSeat({ game: "sample_game", code: "GHJK", playerId: "p-host", isHostingCode: false, newPlayerId, storage });
    expect(otherRoom.playerId).toBe("p-host");
  });

  it("ignores a kept seat it cannot read", () => {
    const storage = memoryStorage();
    storage.setItem(guestSeatKey("sample_game", "BCDF"), "{not json");
    expect(readGuestSeat("sample_game", "BCDF", storage)).toBeNull();
    storage.setItem(guestSeatKey("sample_game", "BCDF"), JSON.stringify({ player_id: "Bad Id!" }));
    expect(readGuestSeat("sample_game", "BCDF", storage)).toBeNull();
    expect(readGuestSeat("sample_game", "bcdf", storage)).toBeNull();
  });

  it("drops a kept seat with no readable token expiry once the default lifetime has passed (R5-n4)", () => {
    const storage = memoryStorage();
    const keptAt = Date.UTC(2026, 10, 1);
    keepGuestSeat("sample_game", "BCDF", { playerId: "p-phone", seatToken: "" }, storage, keptAt);
    expect(readGuestSeat("sample_game", "BCDF", storage, keptAt + GUEST_SEAT_LIFETIME_MS - 1)).toEqual({ playerId: "p-phone", seatToken: "" });
    expect(readGuestSeat("sample_game", "BCDF", storage, keptAt + GUEST_SEAT_LIFETIME_MS)).toBeNull();
    expect(storage.getItem(guestSeatKey("sample_game", "BCDF"))).toBeNull();
    storage.setItem(guestSeatKey("sample_game", "GHJK"), JSON.stringify({ player_id: "p-phone", seat_token: "" }));
    expect(readGuestSeat("sample_game", "GHJK", storage)).toBeNull();
  });

  it("keeps a seat until the expiry its token carries, past the default lifetime (R6-m1)", () => {
    const storage = memoryStorage();
    const keptAt = Date.UTC(2026, 10, 1);
    const expiresAtSeconds = keptAt / 1000 + 30 * 24 * 60 * 60;
    const seatToken = `${expiresAtSeconds}.abc`;
    expect(seatTokenExpiresAtMs(seatToken)).toBe(expiresAtSeconds * 1000);
    expect([seatTokenExpiresAtMs(""), seatTokenExpiresAtMs("0123.abc"), seatTokenExpiresAtMs("abc")]).toEqual([null, null, null]);
    keepGuestSeat("sample_game", "BCDF", { playerId: "p-phone", seatToken }, storage, keptAt);
    const dayEight = keptAt + 8 * 24 * 60 * 60 * 1000;
    expect(readGuestSeat("sample_game", "BCDF", storage, dayEight)).toEqual({ playerId: "p-phone", seatToken });
    expect(readGuestSeat("sample_game", "BCDF", storage, expiresAtSeconds * 1000 - 1)).toEqual({ playerId: "p-phone", seatToken });
    expect(readGuestSeat("sample_game", "BCDF", storage, expiresAtSeconds * 1000)).toBeNull();
    expect(storage.getItem(guestSeatKey("sample_game", "BCDF"))).toBeNull();
  });
});

describe("relay_link seat_moved (review 4, R4-m3)", () => {
  it("stops for good when the seat moved to another tab: no reconnect, and the page hears why", async () => {
    const { link, listOfStatuses, socket } = await openLink();
    const listOfHeard = [];
    link.on("seat_moved", (envelope) => listOfHeard.push(envelope.kind));
    socket.deliver({ kind: "seat_moved", code: "BCDF", player_id: "p-phone" });
    socket.close();
    await wait(700);
    link.connect();
    document.dispatchEvent(new Event("visibilitychange"));
    window.dispatchEvent(new Event("online"));
    await wait(20);
    expect(listOfHeard).toEqual(["seat_moved"]);
    expect(listOfStatuses).toContain(SEAT_MOVED_STATUS);
    expect(listOfStatuses.includes("offline")).toBeFalsy();
    expect(FakeSocket.list.length).toBe(1);
    expect(link.isOpen()).toBeFalsy();
  });
});

describe("relay_link waitForHost (review 4, R4-2)", () => {
  it("answers no_room with a later join while a seated phone waits for the host, then hands over to the page", async () => {
    const { link, listOfStatuses, socket } = await openLink();
    let joinCount = 0;
    let isSeatedBefore = true;
    const listOfNoRooms = [];
    link.on("no_room", () => listOfNoRooms.push(Date.now()));
    link.waitForHost({ isSeatedBefore: () => isSeatedBefore, sendJoin: () => { joinCount += 1; }, waitMs: 300, firstRetryMs: 20, maxRetryMs: 40 });

    socket.deliver({ kind: "no_room", code: "BCDF" });
    await wait(60);
    expect(joinCount).toBe(1);
    expect(listOfNoRooms.length).toBe(0);
    expect(listOfStatuses).toContain(WAITING_FOR_HOST_STATUS);

    // The host is back: the welcome ends the wait, and a later restart waits afresh.
    socket.deliver({ kind: "welcome", code: "BCDF" });
    await wait(400);
    socket.deliver({ kind: "no_room", code: "BCDF" });
    await wait(60);
    expect(joinCount).toBe(2);
    expect(listOfNoRooms.length).toBe(0);

    // Past the wait, the page's own no_room handler runs and no more joins go out.
    const deadline = Date.now() + 1000;
    while (listOfNoRooms.length === 0 && Date.now() < deadline) {
      socket.deliver({ kind: "no_room", code: "BCDF" });
      await wait(50);
    }
    expect(listOfNoRooms.length).toBe(1);
    const joinsAtGivingUp = joinCount;
    await wait(100);
    expect(joinCount).toBe(joinsAtGivingUp);

    // A phone never seated in the room hears no_room at once.
    const fresh = await openLink();
    const listOfFreshNoRooms = [];
    fresh.link.on("no_room", () => listOfFreshNoRooms.push(true));
    isSeatedBefore = false;
    fresh.link.waitForHost({ isSeatedBefore: () => isSeatedBefore, sendJoin: () => { joinCount += 1; } });
    fresh.socket.deliver({ kind: "no_room", code: "BCDF" });
    expect(listOfFreshNoRooms.length).toBe(1);
  });
});

describe("relay_link back/forward cache (kit issue #9)", () => {
  it("a persisted pagehide closes the socket after the page's pagehide handlers", async () => {
    const { link, listOfStatuses, socket } = await openLink();
    // The page's own pagehide work, added after the link: a final party copy.
    let wasSentFromPagehide = false;
    const finalCopy = () => { wasSentFromPagehide = link.send("party_copy", { body: "{}" }); };
    window.addEventListener("pagehide", finalCopy);
    try {
      window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }));
    } finally {
      window.removeEventListener("pagehide", finalCopy);
    }
    expect(wasSentFromPagehide).toBeTruthy();
    expect(socket.listOfSent.map((message) => message.kind)).toEqual(["party_copy"]);
    await wait(5);
    expect(socket.readyState).toBe(3);
    expect(link.isOpen()).toBeFalsy();
    expect(link.isAwayInBackForwardCache).toBeTruthy();
    expect(listOfStatuses).toContain(AWAY_IN_BACK_FORWARD_CACHE_STATUS);
    // Frozen in the cache: no reconnect on a wake or a network return.
    document.dispatchEvent(new Event("visibilitychange"));
    window.dispatchEvent(new Event("online"));
    await wait(700);
    expect(link.socket).toBeNull();
    expect(FakeSocket.list.filter((each) => each.readyState !== 3).length).toBe(0);
    link.stop();
  });

  it("a persisted pageshow reconnects and sends the stored hello", async () => {
    const { link, socket } = await openLink();
    const hello = { kind: "join", code: "BCDF", player_id: "p-phone", seat_token: "9999999999.abc" };
    link.onOpen = () => link.send(hello.kind, hello);
    window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }));
    await wait(5);
    expect(socket.readyState).toBe(3);
    window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }));
    await wait(5);
    const reopened = link.socket;
    expect(reopened === socket).toBeFalsy();
    expect(link.isOpen()).toBeTruthy();
    expect(link.isAwayInBackForwardCache).toBeFalsy();
    expect(reopened.listOfSent).toEqual([hello]);
    link.stop();
  });

  it("a stopped link stays stopped on a persisted pageshow", async () => {
    const { link, socket } = await openLink();
    link.stop();
    window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }));
    window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }));
    await wait(5);
    expect(link.socket).toBe(socket);
    expect(socket.readyState).toBe(3);
    expect(link.isOpen()).toBeFalsy();
  });

  it("closes at once on the document's freeze, before any later task", async () => {
    const { link, socket } = await openLink();
    window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: true }));
    expect(socket.readyState).toBe(1);
    document.dispatchEvent(new Event("freeze"));
    expect(socket.readyState).toBe(3);
    expect(link.isOpen()).toBeFalsy();
    link.stop();
  });
});

describe("relay_link when the page goes for good (week-relay GK10)", () => {
  it("closes the socket before the pagehide is over, after the page's own pagehide listener has sent", async () => {
    FakeSocket.list = [];
    const link = new RelayLink("sample_game", "ws://relay.test/sample_game/ws", { webSocketClass: FakeSocket });
    // Added after the link was made and before it connects.
    const finalCopy = () => link.send("party_copy", { body: "{}" });
    window.addEventListener("pagehide", finalCopy);
    link.connect();
    await wait(5);
    const socket = FakeSocket.list[0];
    try {
      window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: false }));
    } finally {
      window.removeEventListener("pagehide", finalCopy);
    }
    // No task has run since the event: a closed tab's page gets none.
    expect(socket.listOfSent.map((message) => message.kind)).toEqual(["party_copy"]);
    expect(socket.readyState).toBe(3);
    document.dispatchEvent(new Event("visibilitychange"));
    window.dispatchEvent(new Event("online"));
    await wait(700);
    expect(FakeSocket.list.length).toBe(1);
  });

  it("counts no short-lived open against the route, however soon the page goes", async () => {
    const { link } = await openLink();
    window.dispatchEvent(new PageTransitionEvent("pagehide", { persisted: false }));
    expect(link.routeLog.map((entry) => entry.outcome)).toEqual(["open"]);
  });
});

import { describe, it, expect, wait } from "./support/runner.js";
import { RelayLink } from "../kit/relay_link.js";
import { OwnUseTally } from "../../sample_game/web/js/own_use_tally.js";

// A WebSocket stand-in that opens on the next tick and records what is sent.
class OpeningSocket {
  constructor(url) {
    this.url = url;
    this.readyState = 0;
    this.listOfSent = [];
    this.listenersByType = {};
    setTimeout(() => { this.readyState = 1; this.fire("open", {}); }, 0);
  }

  addEventListener(type, listener) { (this.listenersByType[type] ||= []).push(listener); }
  fire(type, event) { for (const listener of this.listenersByType[type] || []) listener(event); }
  send(text) { this.listOfSent.push(JSON.parse(text)); }
  close() { this.readyState = 3; this.fire("close", {}); }
}

function newLink() {
  return new RelayLink("sample_game", "ws://relay.test/sample_game/ws", { webSocketClass: OpeningSocket });
}

// What the sample game's Use does on a guest: count the use only when the link sent it.
function guestUse(tally, link, ownUseCountBefore) {
  tally.noteUse(ownUseCountBefore, link.send("action", { body: JSON.stringify({ act: "use" }) }));
}

describe("sample game own-use tally (issue #5)", () => {
  it("a use the link could not send leaves the sent count unchanged and the page settled", () => {
    const tally = new OwnUseTally();
    const link = newLink();
    guestUse(tally, link, 3);
    expect(tally.sentCount).toBeNull();
    expect(tally.areUsesAnswered(3)).toBe(true);
  });

  it("a use the link sent counts from the walker's use count, and settles once the host counts it", async () => {
    const tally = new OwnUseTally();
    const link = newLink();
    link.connect();
    await wait(5);
    guestUse(tally, link, 3);
    expect(tally.sentCount).toBe(4);
    expect(tally.areUsesAnswered(3)).toBe(false);
    expect(tally.areUsesAnswered(4)).toBe(true);
    link.stop();
    guestUse(tally, link, 3);
    expect(tally.sentCount).toBe(4);
  });

  it("a welcome starts the tally over, so a use lost before it no longer holds the page unsettled", () => {
    const tally = new OwnUseTally();
    tally.noteUse(5, true);
    expect(tally.areUsesAnswered(5)).toBe(false);
    tally.welcomeArrived();
    expect(tally.sentCount).toBeNull();
    expect(tally.areUsesAnswered(5)).toBe(true);
    tally.noteUse(5, true);
    expect(tally.sentCount).toBe(6);
  });

  it("taking over as host starts the tally over", () => {
    const tally = new OwnUseTally();
    tally.noteUse(2, true);
    tally.noteUse(2, true);
    expect(tally.areUsesAnswered(3)).toBe(false);
    tally.tookOverAsHost();
    expect(tally.sentCount).toBeNull();
    expect(tally.areUsesAnswered(3)).toBe(true);
  });

  it("a use from before a welcome that lands late leaves the page settled", () => {
    const tally = new OwnUseTally();
    tally.noteUse(4, true);
    tally.welcomeArrived();
    tally.noteUse(5, true);
    expect(tally.sentCount).toBe(6);
    expect(tally.areUsesAnswered(5)).toBe(false);
    expect(tally.areUsesAnswered(6)).toBe(true);
    expect(tally.areUsesAnswered(7)).toBe(true);
  });

  it("a page with no walker of its own is not settled", () => {
    expect(new OwnUseTally().areUsesAnswered(null)).toBe(false);
  });
});

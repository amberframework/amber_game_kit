import { describe, it, expect } from "./support/runner.js";
import { PartyCopyPacer, PARTY_COPY_EVERY_MS, PARTY_COPY_BURST, PARTY_COPY_MARGIN_MS } from "../kit/party_copy_pacer.js";

// The relay's per-room `party_copy` allowance as kind_allowance.cr keeps it:
// starts full at the burst and refills continuously at one per 30 s.
class RelayRoomAllowance {
  constructor(now) {
    this.tokens = PARTY_COPY_BURST;
    this.refilledAt = now;
  }

  isSpent(now) {
    this.tokens = Math.min(PARTY_COPY_BURST, this.tokens + (now - this.refilledAt) / PARTY_COPY_EVERY_MS);
    this.refilledAt = now;
    if (this.tokens < 1) return false;
    this.tokens -= 1;
    return true;
  }
}

// A host page's sends through the pacer, each checked against the relay.
// delayMs(n) is how late the nth copy reaches the relay; copies arrive in order.
function hostAt(startMs = 1000, delayMs = () => 0, { keepOneForHandoff = true } = {}) {
  let clock = startMs;
  let lastArrivalAt = -Infinity;
  const pacer = new PartyCopyPacer({ keepOneForHandoff, now: () => clock });
  const relay = new RelayRoomAllowance(clock);
  const listOfSends = [];
  const send = (reason) => {
    lastArrivalAt = Math.max(lastArrivalAt, clock + delayMs(listOfSends.length));
    listOfSends.push({ reason, at: clock, isPassed: relay.isSpent(lastArrivalAt) });
    pacer.copySent(clock);
  };
  return {
    pacer, listOfSends,
    advance(ms) { clock += ms; },
    ordinaryCopy(reason) {
      if (!pacer.isCopyDue(clock)) return false;
      send(reason);
      return true;
    },
    finalCopy() {
      if (!pacer.pagehideMaySpendReserve(clock)) return false;
      send("pagehide");
      return true;
    },
    // A copy the party must hear at once, as the sample game sends it: due
    // like an ordinary copy, or on the reserve.
    urgentCopy(reason) {
      if (!pacer.isCopyDue(clock) && !pacer.isReserveCopyDue(clock)) return false;
      send(reason);
      return true;
    },
    // The frame loop: a held copy goes once one is due.
    frame() { if (pacer.isCopyWaiting()) this.ordinaryCopy("held"); },
  };
}

describe("party_copy_pacer (kit issues #11 item 4, #2)", () => {
  it("names the relay's party_copy allowance: one per 30 s, burst 2", () => {
    const pacer = new PartyCopyPacer({ now: () => 0 });
    expect([pacer.everyMs, pacer.burst, pacer.keepOneForHandoff]).toEqual([30_000, 2, true]);
    expect(pacer.isCopyWaiting()).toBeFalsy();
  });

  it("two joins in a row and a pagehide stay inside the room's allowance with the final copy sent", () => {
    const host = hostAt();
    expect(host.ordinaryCopy("first join")).toBeTruthy();
    host.advance(200);
    expect(host.ordinaryCopy("second join")).toBeFalsy();
    expect(host.pacer.isCopyWaiting()).toBeTruthy();
    host.advance(200);
    expect(host.finalCopy()).toBeTruthy();
    expect(host.listOfSends.map((send) => send.reason)).toEqual(["first join", "pagehide"]);
    expect(host.listOfSends.every((send) => send.isPassed)).toBeTruthy();
    expect(host.pacer.isCopyWaiting()).toBeFalsy();
    // Nothing is left for another copy straight away.
    expect(host.pacer.pagehideMaySpendReserve()).toBeFalsy();
  });

  it("a held copy goes out when the allowance refills, and every copy the relay sees passes", () => {
    const host = hostAt();
    host.ordinaryCopy("first join");
    host.advance(1000);
    expect(host.ordinaryCopy("second join")).toBeFalsy();
    for (let elapsed = 0; elapsed < 40_000; elapsed += 16) {
      host.advance(16);
      host.frame();
    }
    expect(host.listOfSends.map((send) => send.reason)).toEqual(["first join", "held"]);
    const held = host.listOfSends[1];
    expect(held.at - host.listOfSends[0].at).toBeGreaterThan(PARTY_COPY_EVERY_MS - 1);
    expect(held.at - host.listOfSends[0].at).toBeLessThan(PARTY_COPY_EVERY_MS + PARTY_COPY_MARGIN_MS + 20);
    expect(host.listOfSends.every((send) => send.isPassed)).toBeTruthy();
    expect(host.pacer.isCopyWaiting()).toBeFalsy();
    // The reserve was kept the whole time: the host can still leave with a final copy.
    expect(host.finalCopy()).toBeTruthy();
    expect(host.listOfSends.every((send) => send.isPassed)).toBeTruthy();
  });

  const listOfDelays = [
    ["with every copy on time", () => 0],
    ["with copies reaching the relay up to the margin late", (n) => (n % 3 === 0 ? PARTY_COPY_MARGIN_MS : (n * 37) % 200)],
  ];
  for (const keepOneForHandoff of [true, false]) {
  for (const [label, delayMs] of listOfDelays) {
    it(`a busy room (a copy every 30 s, joins, pagehides) never sends past the relay's allowance, ${label}, keepOneForHandoff ${keepOneForHandoff}`, () => {
      const host = hostAt(1000, delayMs, { keepOneForHandoff });
      let lastEveryAt = -Infinity;
      for (let at = 0; at < 10 * 60_000; at += 50) {
        host.advance(50);
        if (at - lastEveryAt >= PARTY_COPY_EVERY_MS && host.ordinaryCopy("every 30 s")) lastEveryAt = at;
        if (at % 7_000 === 0) host.ordinaryCopy("join");
        if (at % 95_000 === 0) host.finalCopy();
        host.frame();
      }
      expect(host.listOfSends.length).toBeGreaterThan(19);
      expect(host.listOfSends.filter((send) => !send.isPassed)).toEqual([]);
    });
  }
  }

  it("without keepOneForHandoff an ordinary copy may spend the whole burst", () => {
    let clock = 0;
    const pacer = new PartyCopyPacer({ keepOneForHandoff: false, now: () => clock });
    expect(pacer.isCopyDue()).toBeTruthy();
    pacer.copySent();
    expect(pacer.isCopyDue()).toBeTruthy();
    pacer.copySent();
    expect(pacer.isCopyDue()).toBeFalsy();
    clock += PARTY_COPY_EVERY_MS - 1;
    expect(pacer.isCopyDue()).toBeFalsy();
    clock += PARTY_COPY_MARGIN_MS + 2;
    expect(pacer.isCopyDue()).toBeTruthy();
  });
});

describe("party_copy_pacer after a promotion (review of PR #13, m2)", () => {
  it("a host that took over a room whose allowance the host before it spent sends nothing the relay drops", () => {
    let clock = 5000;
    const relay = new RelayRoomAllowance(0);
    // The leaving host spent the room's whole allowance just before it left.
    expect(relay.isSpent(4000)).toBeTruthy();
    expect(relay.isSpent(4100)).toBeTruthy();
    const pacer = new PartyCopyPacer({ now: () => clock });
    pacer.tookOverRoom(clock);
    const listOfPassed = [];
    for (; clock < 5000 + 3 * PARTY_COPY_EVERY_MS; clock += 50) {
      if (pacer.isCopyDue(clock)) { listOfPassed.push(relay.isSpent(clock)); pacer.copySent(clock); }
      else if (pacer.pagehideMaySpendReserve(clock) && clock % 10_000 === 0) { listOfPassed.push(relay.isSpent(clock)); pacer.copySent(clock); }
    }
    expect(listOfPassed.length).toBeGreaterThan(1);
    expect(listOfPassed.every((isPassed) => isPassed)).toBeTruthy();
  });
});

describe("party_copy_pacer at the margin's edge (review of PR #13, N1)", () => {
  it("a copy that reached the relay late still counts against copies sent soon after the next refill, in both modes", () => {
    for (const keepOneForHandoff of [true, false]) {
      for (let gapMs = 0; gapMs <= 1200; gapMs += 3) {
        // The first copy reaches the relay 500 ms late; later ones on time.
        const host = hostAt(0, (n) => (n === 0 ? PARTY_COPY_MARGIN_MS : 0), { keepOneForHandoff });
        host.ordinaryCopy("first");
        host.advance(PARTY_COPY_EVERY_MS);
        host.ordinaryCopy("second") || host.finalCopy();
        host.advance(gapMs);
        host.ordinaryCopy("third") || host.finalCopy();
        host.advance(1);
        host.finalCopy();
        const listOfDropped = host.listOfSends.filter((send) => !send.isPassed);
        expect([keepOneForHandoff, gapMs, listOfDropped]).toEqual([keepOneForHandoff, gapMs, []]);
      }
    }
  });
});

describe("party_copy_pacer tookOverRoom (review of PR #13, P1)", () => {
  it("counts the room's allowance as spent once, however often it is called, and holds copies only as long as the relay needs", () => {
    for (const calls of [1, 2, 5]) {
      let clock = 10_000;
      const pacer = new PartyCopyPacer({ now: () => clock });
      pacer.copySent(clock - 20_000);
      for (let count = 0; count < calls; count += 1) pacer.tookOverRoom(clock);
      expect(pacer.listOfSentAt.length).toBe(PARTY_COPY_BURST);
      // The reserve refills one refill after the takeover, the whole burst two.
      clock += PARTY_COPY_EVERY_MS + 1;
      expect([calls, pacer.pagehideMaySpendReserve(clock)]).toEqual([calls, true]);
      expect([calls, pacer.isCopyDue(clock)]).toEqual([calls, false]);
      clock += PARTY_COPY_EVERY_MS;
      expect([calls, pacer.isCopyDue(clock)]).toEqual([calls, true]);
    }
  });

  it("reconnects that each take the room over again never push the hold past one burst (review of PR #13, Q6)", () => {
    let clock = 0;
    const pacer = new PartyCopyPacer({ now: () => clock });
    for (let reconnect = 0; reconnect < 10; reconnect += 1) {
      pacer.tookOverRoom(clock);
      clock += 1000;
    }
    // The last takeover, at 9 000 ms, counts the burst as spent at 8 500 ms
    // (marginMs before it); each copy counts as arriving marginMs + 1 ms later.
    const firstDueAt = 9000 - PARTY_COPY_MARGIN_MS + 2 * PARTY_COPY_EVERY_MS + PARTY_COPY_MARGIN_MS + 1;
    expect(firstDueAt).toBe(69_001);
    expect(pacer.isCopyDue(firstDueAt - 1)).toBeFalsy();
    expect(pacer.isCopyDue(firstDueAt)).toBeTruthy();
  });

  it("keeps a copy sent within the last marginMs before a takeover, and drops one sent just before that (review of PR #13, Q6)", () => {
    const pacer = new PartyCopyPacer({ now: () => 0 });
    pacer.copySent(99_800);
    pacer.tookOverRoom(100_000);
    expect(pacer.listOfSentAt).toEqual([99_500, 99_500, 99_800]);
    const earlier = new PartyCopyPacer({ now: () => 0 });
    earlier.copySent(99_500);
    earlier.tookOverRoom(100_000);
    expect(earlier.listOfSentAt).toEqual([99_500, 99_500]);
  });
});

describe("party_copy_pacer isReserveCopyDue (review of PR #13, R2, R3)", () => {
  it("lets a copy the party must hear at once spend the reserve, and never more than the relay allows", () => {
    const host = hostAt();
    host.ordinaryCopy("join");
    host.advance(3000);
    expect(host.ordinaryCopy("ordinary")).toBeFalsy();
    expect(host.urgentCopy("new stint")).toBeTruthy();
    expect(host.listOfSends.map((send) => send.reason)).toEqual(["join", "new stint"]);
    // The stated cost: no final copy right after it, and one again once a copy refills.
    expect(host.finalCopy()).toBeFalsy();
    expect(host.urgentCopy("second stint")).toBeFalsy();
    // The frame loop and an urgent copy every frame for 70 s: every send passes the relay.
    for (let elapsedMs = 0; elapsedMs < 70_000; elapsedMs += 16) {
      host.advance(16);
      host.urgentCopy("urgent");
      host.frame();
    }
    expect(host.listOfSends.length > 2).toBeTruthy();
    expect(host.listOfSends.filter((send) => !send.isPassed)).toEqual([]);
  });

  it("gives the final copy back within one refill of the urgent copy", () => {
    const host = hostAt();
    host.ordinaryCopy("join");
    host.advance(3000);
    host.urgentCopy("new stint");
    const urgentAt = host.listOfSends[1].at;
    const pacer = host.pacer;
    const firstFinalAt = urgentAt + PARTY_COPY_EVERY_MS - 3000 + PARTY_COPY_MARGIN_MS + 1;
    expect(firstFinalAt - urgentAt <= 30_501).toBeTruthy();
    expect(pacer.pagehideMaySpendReserve(firstFinalAt - 1)).toBeFalsy();
    expect(pacer.pagehideMaySpendReserve(firstFinalAt)).toBeTruthy();
  });
});

describe("party_copy_pacer stopSending (issue #14: a page whose adoption was refused)", () => {
  it("refuses every copy and holds none while stopped, and sends again as the allowance lets it once resumed", () => {
    const host = hostAt();
    host.ordinaryCopy("join");
    host.advance(1000);
    // An ordinary copy is held for lack of allowance.
    expect(host.ordinaryCopy("held")).toBeFalsy();
    expect(host.pacer.isCopyWaiting()).toBeTruthy();
    host.pacer.stopSending();
    expect(host.pacer.isSendingStopped()).toBeTruthy();
    // The held copy is dropped, and nothing goes: ordinary, urgent, final or held.
    expect(host.pacer.isCopyWaiting()).toBeFalsy();
    host.advance(10 * PARTY_COPY_EVERY_MS);
    expect([host.ordinaryCopy("ordinary"), host.urgentCopy("urgent"), host.finalCopy()]).toEqual([false, false, false]);
    host.frame();
    expect(host.pacer.isCopyWaiting()).toBeFalsy();
    expect(host.listOfSends.map((send) => send.reason)).toEqual(["join"]);
    // A second stop changes nothing.
    host.pacer.stopSending();
    expect(host.pacer.isSendingStopped()).toBeTruthy();
    host.pacer.resumeSending();
    expect(host.pacer.isSendingStopped()).toBeFalsy();
    expect(host.ordinaryCopy("adopted")).toBeTruthy();
    expect(host.listOfSends.every((send) => send.isPassed)).toBeTruthy();
  });

  it("starts sending, and a resume without a stop changes nothing", () => {
    const pacer = new PartyCopyPacer({ now: () => 0 });
    expect(pacer.isSendingStopped()).toBeFalsy();
    pacer.resumeSending();
    expect([pacer.isSendingStopped(), pacer.isCopyDue(0), pacer.isReserveCopyDue(0), pacer.pagehideMaySpendReserve(0)]).toEqual([false, true, true, true]);
  });
});

describe("party_copy_pacer roomAllowanceReported (issue #14: the relay reports the party_copy allowance in welcome)", () => {
  const reportedAt = 100_000;
  const pacerReporting = (refillMs) => {
    const pacer = new PartyCopyPacer({ now: () => reportedAt });
    pacer.roomAllowanceReported(refillMs, reportedAt);
    return pacer;
  };

  it("counts a full allowance (0) as the whole burst there", () => {
    const pacer = pacerReporting(0);
    expect(pacer.listOfSentAt).toEqual([]);
    expect(pacer.isCopyDue(reportedAt)).toBeTruthy();
  });

  // Review of PR #60, MAJOR 1: a page promoted through a welcome has just run
  // tookOverRoom (the whole burst spent); the relay's 0 for a full room must
  // undo that worst case, or the first copy waits a minute.
  it("lets a page that took over the room send at once when the welcome then reports a full allowance (0)", () => {
    const pacer = new PartyCopyPacer({ now: () => reportedAt });
    pacer.tookOverRoom(reportedAt);
    expect(pacer.isCopyDue(reportedAt)).toBeFalsy();
    pacer.roomAllowanceReported(0, reportedAt);
    expect(pacer.isCopyDue(reportedAt)).toBeTruthy();
  });

  it("keeps tookOverRoom's worst case when the welcome carries no field (an older relay)", () => {
    const pacer = new PartyCopyPacer({ now: () => reportedAt });
    pacer.tookOverRoom(reportedAt);
    pacer.roomAllowanceReported(undefined, reportedAt);
    expect(pacer.isCopyDue(reportedAt)).toBeFalsy();
  });

  it("counts one copy short (30 000 ms) as the reserve there and the burst back one refill later", () => {
    const pacer = pacerReporting(PARTY_COPY_EVERY_MS);
    expect(pacer.isReserveCopyDue(reportedAt)).toBeTruthy();
    expect(pacer.isCopyDue(reportedAt + PARTY_COPY_EVERY_MS - 1)).toBeFalsy();
    expect(pacer.isCopyDue(reportedAt + PARTY_COPY_EVERY_MS)).toBeTruthy();
  });

  it("counts the whole burst spent (60 000 ms, the largest the relay reports) exactly, and a larger value as the whole burst", () => {
    for (const refillMs of [2 * PARTY_COPY_EVERY_MS, 2 * PARTY_COPY_EVERY_MS + 1, 10 * PARTY_COPY_EVERY_MS]) {
      const pacer = pacerReporting(refillMs);
      expect([refillMs, pacer.pagehideMaySpendReserve(reportedAt + PARTY_COPY_EVERY_MS - 1)]).toEqual([refillMs, false]);
      expect([refillMs, pacer.pagehideMaySpendReserve(reportedAt + PARTY_COPY_EVERY_MS)]).toEqual([refillMs, true]);
      expect([refillMs, pacer.isCopyDue(reportedAt + 2 * PARTY_COPY_EVERY_MS - 1)]).toEqual([refillMs, false]);
      expect([refillMs, pacer.isCopyDue(reportedAt + 2 * PARTY_COPY_EVERY_MS)]).toEqual([refillMs, true]);
    }
  });

  it("changes nothing for a value that is not a number of 0 or more", () => {
    for (const refillMs of [undefined, null, -1, Number.NaN, "30000"]) {
      const pacer = new PartyCopyPacer({ now: () => reportedAt });
      pacer.copySent(reportedAt - 10_000);
      pacer.roomAllowanceReported(refillMs, reportedAt);
      expect([String(refillMs), pacer.listOfSentAt]).toEqual([String(refillMs), [reportedAt - 10_000]]);
    }
  });

  it("replaces what the page knew, keeping its copies from the last marginMs", () => {
    const pacer = new PartyCopyPacer({ now: () => reportedAt });
    pacer.copySent(reportedAt - 20_000);
    pacer.copySent(reportedAt - PARTY_COPY_MARGIN_MS + 1);
    pacer.roomAllowanceReported(0, reportedAt);
    expect(pacer.listOfSentAt).toEqual([reportedAt - PARTY_COPY_MARGIN_MS + 1]);
  });

  it("a reloaded host paced from the relay's report sends nothing the relay drops, the final copy included (review of PR #13, Q1)", () => {
    for (let reportDelayMs = 0; reportDelayMs <= 600; reportDelayMs += 150) {
      for (let lastCopyAgoMs = 0; lastCopyAgoMs <= 61_000; lastCopyAgoMs += 1_000) {
        // The previous page spent the whole burst; the relay reports at welcomeAt and the page hears it reportDelayMs later.
        let clock = 200_000;
        const relay = new RelayRoomAllowance(0);
        relay.isSpent(clock - lastCopyAgoMs - 1_000);
        relay.isSpent(clock - lastCopyAgoMs);
        const welcomeAt = clock;
        const tokensAtWelcome = Math.min(PARTY_COPY_BURST, relay.tokens + (welcomeAt - relay.refilledAt) / PARTY_COPY_EVERY_MS);
        const refillMs = Math.ceil((PARTY_COPY_BURST - tokensAtWelcome) * PARTY_COPY_EVERY_MS);
        clock += reportDelayMs;
        const pacer = new PartyCopyPacer({ now: () => clock });
        pacer.roomAllowanceReported(refillMs, clock);
        const listOfSends = [];
        for (let step = 0; step < 4_000; step += 1) {
          clock += 25;
          const isFinal = step % 700 === 699;
          const isDue = isFinal ? pacer.pagehideMaySpendReserve(clock) : pacer.isCopyDue(clock);
          if (isDue) {
            listOfSends.push({ at: clock, isPassed: relay.isSpent(clock) });
            pacer.copySent(clock);
          }
        }
        expect([reportDelayMs, lastCopyAgoMs, listOfSends.filter((send) => !send.isPassed)]).toEqual([reportDelayMs, lastCopyAgoMs, []]);
        expect(listOfSends.length > 0).toBeTruthy();
      }
    }
  });
});

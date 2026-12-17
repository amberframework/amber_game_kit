import { describe, it, expect } from "./support/runner.js";
import { PartyCopyPacer } from "../kit/party_copy_pacer.js";
import { isSendingStoppedAfter, applySendingMoment, MOMENT } from "../../sample_game/web/js/party_copy_sending.js";

// Review of PR #50, MAJOR 1: after a refused adoption, a reconnect brought a
// host welcome for the same world and turned sending back on, so the page
// sent the world it could not adopt as the room's copy. MINOR 1: "Play from
// theirs" left sending stopped.
describe("sample game party copy sending (issue #14, review of PR #50)", () => {
  const listOfRows = [
    // moment, stopped before, stopped after
    [MOMENT.ADOPTION_REFUSED, false, true],
    [MOMENT.ADOPTION_REFUSED, true, true],
    [MOMENT.ADOPTED, true, false],
    [MOMENT.ADOPTED, false, false],
    [MOMENT.REOPENED_KEPT_WORLD, true, false],
    [MOMENT.PLAYED_FROM_OFFERED_COPY, true, false],
    [MOMENT.HOST_WELCOME_FOR_HELD_WORLD, true, true],
    [MOMENT.HOST_WELCOME_FOR_HELD_WORLD, false, false],
  ];
  for (const [moment, isStoppedBefore, isStoppedAfter] of listOfRows) {
    it(`${moment} with sending ${isStoppedBefore ? "stopped" : "on"} leaves it ${isStoppedAfter ? "stopped" : "on"}`, () => {
      expect(isSendingStoppedAfter(moment, isStoppedBefore)).toBe(isStoppedAfter);
    });
  }

  it("refuses a moment it has no rule for", () => {
    expect(() => isSendingStoppedAfter("welcome", false)).toThrow(/unknown party copy sending moment: welcome/);
  });

  it("keeps a refused page from sending across a reconnect's host welcome, and sends again after Play from theirs", () => {
    const now = 100_000;
    const pacer = new PartyCopyPacer({ now: () => now });
    pacer.tookOverRoom(now - 120_000); // the allowance is full again by now
    applySendingMoment(pacer, MOMENT.ADOPTION_REFUSED);
    expect(pacer.isCopyDue(now)).toBeFalsy();
    applySendingMoment(pacer, MOMENT.HOST_WELCOME_FOR_HELD_WORLD); // the socket came back
    pacer.roomAllowanceReported(0, now); // the same welcome's party_copy_refill_ms (#60): a full allowance
    expect(pacer.isCopyDue(now)).toBeFalsy();
    expect(pacer.isReserveCopyDue(now)).toBeFalsy();
    applySendingMoment(pacer, MOMENT.PLAYED_FROM_OFFERED_COPY);
    expect(pacer.isReserveCopyDue(now)).toBeTruthy();
    expect(pacer.isCopyDue(now)).toBeTruthy();
  });

  it("leaves a host that holds its world sending across a reconnect", () => {
    const now = 100_000;
    const pacer = new PartyCopyPacer({ now: () => now });
    applySendingMoment(pacer, MOMENT.HOST_WELCOME_FOR_HELD_WORLD);
    expect(pacer.isCopyDue(now)).toBeTruthy();
  });
});

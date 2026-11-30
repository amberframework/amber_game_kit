import { describe, it, expect } from "./support/runner.js";
import { PeerMotion, encodePosition, decodePosition, positionsInEnvelope, DRAW_DELAY_MS, POSITION_SEND_MS } from "../kit/peer_motion.js";

function position(x, sentAt, y = 50) {
  return { place: 1, x, y, facing: "right", moving: true, sentAt };
}

describe("peer_motion", () => {
  it("drops a sample that arrives twice (relay and direct link) without disturbing the walk", () => {
    const motion = new PeerMotion(position(10, 1000), 1100);
    motion.add(position(20, 1000 + POSITION_SEND_MS), 1100 + POSITION_SEND_MS);
    expect(motion.samples.length).toBe(2);
    // The same sample again, a little later, over the other path.
    motion.add(position(20, 1000 + POSITION_SEND_MS), 1100 + POSITION_SEND_MS + 30);
    expect(motion.samples.length).toBe(2);
    expect(motion.clockOffset).toBe(100);
  });

  it("without the guard a repeated stamp would have reset the samples", () => {
    const motion = new PeerMotion(position(10, 1000), 1100);
    motion.add(position(20, 1167), 1267);
    // A different position with an old stamp is a restart, not a duplicate.
    motion.add(position(25, 1167), 1300);
    expect(motion.samples.length).toBe(1);
  });

  it("draws the peer DRAW_DELAY_MS in the past, between the two samples around that moment", () => {
    const motion = new PeerMotion(position(0, 1000), 1000);
    motion.add(position(30, 1100), 1100);
    motion.advance(1050 + DRAW_DELAY_MS);
    expect(motion.drawX).toBeCloseTo(15);
    motion.advance(2000 + DRAW_DELAY_MS);
    expect(motion.drawX).toBe(30);
  });

  it("encodes and decodes the compact position array", () => {
    const encoded = encodePosition(2, 10.04, 20.06, "left", true);
    expect(encoded).toEqual([2, 10, 20.1, "l", 1]);
    expect(decodePosition([...encoded, 5000])).toEqual({ place: 2, x: 10, y: 20.1, facing: "left", moving: true, sentAt: 5000 });
    const list = positionsInEnvelope({ kind: "peers", body: JSON.stringify({ p1: encoded, p2: "junk" }) });
    expect(list.map(([id]) => id)).toEqual(["p1"]);
  });
});

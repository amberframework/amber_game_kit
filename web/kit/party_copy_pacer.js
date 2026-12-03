// Lifted from Woodshop web/js/shop_link.js (sendPartyCopy and its allowance).
//
// Paces a host page's `party_copy` sends inside the relay's allowance for the
// room (kit issues #11 item 4 and #2): the relay lets a room send one party
// copy per 30 s with a burst of 2 (message_kind.cr, `party_copy`, a bucket
// that starts full and refills continuously, kind_allowance.cr), and drops a
// copy past that without a word. A page cannot see the relay's bucket, so it
// keeps the same bucket itself and sends only what the relay will pass.
//
// With keepOneForHandoff (the default), an ordinary copy (every 30 s, a
// player joining, a handoff) is due only while the whole burst is there, so
// one copy always stays in reserve, and the final copy on pagehide may spend
// it: a host that leaves always gets its last world out to the party. A copy
// that is not due is held: isCopyWaiting() answers true until a copy is
// sent, and the page sends it once isCopyDue(now) answers true again.
//
//   const pacer = new PartyCopyPacer();
//   function sendPartyCopy(now = performance.now()) {
//     if (!pacer.isCopyDue(now)) return false;           // held, sent later
//     if (link.send("party_copy", { body })) { pacer.copySent(now); return true; }
//     return false;
//   }
//   // each frame: if (pacer.isCopyWaiting()) sendPartyCopy();
//   // pagehide:   if (pacer.pagehideMaySpendReserve()) { link.send(...); pacer.copySent(); }
//
// The relay counts per room, not per host: a guest promoted to host starts a
// fresh pacer while the room's bucket may be partly spent by the host before
// it, so its first copies can still be dropped. It catches up at the next
// refill.

export const PARTY_COPY_EVERY_MS = 30_000;
export const PARTY_COPY_BURST = 2;
// How much later than the page sent it a copy may reach the relay. The pacer
// counts every copy it sent as spent that much later, so a copy that was
// slow on the way never makes the next one arrive early.
export const PARTY_COPY_MARGIN_MS = 500;

export class PartyCopyPacer {
  // everyMs: one copy refills per everyMs; burst: the most the room may send
  // at once. Both match the relay's `party_copy` kind. keepOneForHandoff
  // keeps one copy for the final pagehide copy; marginMs is how late a copy
  // may reach the relay. now() is for specs.
  constructor({ everyMs = PARTY_COPY_EVERY_MS, burst = PARTY_COPY_BURST, keepOneForHandoff = true, marginMs = PARTY_COPY_MARGIN_MS,
    now = () => performance.now() } = {}) {
    this.everyMs = everyMs;
    this.burst = burst;
    this.keepOneForHandoff = keepOneForHandoff;
    this.marginMs = marginMs;
    this.now = now;
    // The bucket as the moment it is full again: at fullAt the room may send
    // the whole burst, and each everyMs before it is one copy fewer. Kept as
    // a time, not a running fraction, so no rounding drifts it ahead of the relay.
    this.fullAt = now();
    this.lastSentAt = -Infinity;
    this.isWaiting = false;
    this.sentCount = 0;
  }

  // Whether *count* copies may go at *now*, counted at the earliest moment a
  // copy sent now can reach the relay after the last one did.
  hasAllowanceFor(count, now = this.now()) {
    const reachesRelayAt = Math.max(now, this.lastSentAt + this.marginMs);
    return this.fullAt - reachesRelayAt <= (this.burst - count) * this.everyMs;
  }

  // Whether an ordinary copy may go at *now*. One that may not is held
  // (isCopyWaiting) until a copy goes.
  isCopyDue(now = this.now()) {
    const isDue = this.hasAllowanceFor(this.keepOneForHandoff ? this.burst : 1, now);
    if (!isDue) this.isWaiting = true;
    return isDue;
  }

  // The page sent a copy at *now*: it spends one, and any held copy is
  // answered by it.
  copySent(now = this.now()) {
    this.fullAt = Math.max(this.fullAt, now + this.marginMs) + this.everyMs;
    this.lastSentAt = now;
    this.isWaiting = false;
    this.sentCount += 1;
  }

  // True while a copy was held back and none has gone since.
  isCopyWaiting() { return this.isWaiting; }

  // Whether the final copy on pagehide may go at *now*: it may spend the
  // copy kept in reserve.
  pagehideMaySpendReserve(now = this.now()) {
    return this.hasAllowanceFor(1, now);
  }
}

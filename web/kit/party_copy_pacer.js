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
// one copy stays in reserve, and the final copy on pagehide may spend it, so
// a host that leaves gets its last world out to the party unless an urgent
// copy (isReserveCopyDue) spent the reserve within the last 30 s, or the
// page reloaded within a minute of the room's last copies (below). A copy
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
// The relay counts per room, not per host: a guest promoted to host calls
// tookOverRoom(now), and its pacer counts the room's whole allowance as
// spent by the host before it, so its first copies wait for the refill
// rather than being dropped. A fresh page (a reload, a new tab, another
// device) starts with a pacer that knows none of the room's recent copies,
// so every host page passes the host welcome's party_copy_refill_ms to
// roomAllowanceReported(refillMs, now), after any tookOverRoom: the pacer
// then counts the room's bucket as the relay does, and the relay drops none
// of its copies. On a relay whose welcome has no party_copy_refill_ms, a host
// that reopens or rejoins its own room on a fresh page within a minute of the
// room's last copies may have its copies dropped by the relay for up to a
// minute, the final copy on pagehide included.
//
// A page whose adoption of the room's world was refused holds no world it
// may send as the room's: it calls stopSending(), and every copy (ordinary,
// urgent or final) is refused, and none is held, until resumeSending() after
// it adopts the room's world or hosts a world of its own again.
//
// How the bound is kept: the relay's bucket is a capped bucket, so its
// deficit when a copy arrives is the largest, over each copy j sent since,
// of (copies from j on) x everyMs - (time since copy j arrived). The pacer
// takes each copy as reaching the relay as late as marginMs after it was
// sent, and the copy it is about to send as early as now (but never before
// the one sent before it, since a socket keeps order), which gives the
// relay's allowance its lowest possible value; a copy goes only when even
// that value has room. Each copy counts as arriving 1 ms later still, for
// the relay's floating-point sums.

export const PARTY_COPY_EVERY_MS = 30_000;
export const PARTY_COPY_BURST = 2;
// How much later than the page sent it a copy may reach the relay.
export const PARTY_COPY_MARGIN_MS = 500;
const SLACK_MS = 1;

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
    // When each recent copy was sent (the room's, as far as this page knows), oldest first.
    this.listOfSentAt = [];
    this.isWaiting = false;
    this.sentCount = 0;
    this.isStopped = false;
  }

  // The most the relay's bucket can be short of full (in ms of refill) when
  // a copy sent at *now* reaches it.
  worstDeficitMsAt(now) {
    const list = this.listOfSentAt;
    let deficit = 0;
    for (let index = 0; index < list.length; index += 1) {
      const sinceArrivalMs = Math.max(0, now - list[index] - this.marginMs - SLACK_MS);
      deficit = Math.max(deficit, (list.length - index) * this.everyMs - sinceArrivalMs);
    }
    return deficit;
  }

  // Whether *count* copies may go at *now*.
  hasAllowanceFor(count, now = this.now()) {
    return this.worstDeficitMsAt(now) <= (this.burst - count) * this.everyMs;
  }

  // Whether an ordinary copy may go at *now*. One that may not is held
  // (isCopyWaiting) until a copy goes.
  isCopyDue(now = this.now()) {
    if (this.isStopped) return false;
    const isDue = this.hasAllowanceFor(this.keepOneForHandoff ? this.burst : 1, now);
    if (!isDue) this.isWaiting = true;
    return isDue;
  }

  // The page sent a copy at *now*: it spends one, and any held copy is
  // answered by it.
  copySent(now = this.now()) {
    this.listOfSentAt.push(now);
    // The oldest copy stops counting once a later copy k places on always
    // weighs at least as much: it was sent k refills after it, plus the
    // margin and the slack, so the later copy's term stays at least as large
    // even while the older one has not yet counted as arrived. Both terms
    // then fall at the same pace, and every new copy adds to both.
    const list = this.listOfSentAt;
    const isOldestOutweighed = () => list.some((sentAt, k) => k > 0 && sentAt - list[0] >= k * this.everyMs + this.marginMs + SLACK_MS);
    while (list.length > 1 && isOldestOutweighed()) list.shift();
    this.isWaiting = false;
    this.sentCount += 1;
  }

  // This page became host of a room another host was playing in at *now*:
  // the room's allowance may be spent, so it counts as spent. The relay's
  // bucket is never more than one burst short, so the copies counted before
  // that moment no longer matter and a second call at the same moment
  // changes nothing; copies sent within the last marginMs still count.
  tookOverRoom(now = this.now()) {
    const spentAt = now - this.marginMs;
    this.listOfSentAt = this.listOfSentAt.filter((sentAt) => sentAt > spentAt);
    this.listOfSentAt.unshift(...Array(this.burst).fill(spentAt));
  }

  // The relay's host `welcome` said the room's allowance needs *refillMs* to
  // be full again (`party_copy_refill_ms`): the pacer counts the room's
  // allowance as the relay does at *now*, so a fresh page (a reload, a new
  // tab, another device) sends nothing the relay drops. Copies this page sent
  // within the last marginMs still count, since the relay may not have
  // counted them yet. A value that is not a number of 0 or more changes
  // nothing; one above the whole burst counts as the whole burst.
  roomAllowanceReported(refillMs, now = this.now()) {
    if (typeof refillMs !== "number" || !(refillMs >= 0)) return;
    const shortMs = Math.min(refillMs, this.burst * this.everyMs);
    const count = Math.ceil(shortMs / this.everyMs);
    // count copies sent at spentAt, counted as arriving marginMs + SLACK_MS
    // later, leave the bucket exactly shortMs short at now.
    const spentAt = now - this.marginMs - SLACK_MS - (count * this.everyMs - shortMs);
    const listOfRecent = this.listOfSentAt.filter((sentAt) => sentAt > now - this.marginMs);
    this.listOfSentAt = [...Array(count).fill(spentAt), ...listOfRecent];
  }

  // True while a copy was held back and none has gone since.
  isCopyWaiting() { return this.isWaiting; }

  // Whether the final copy on pagehide may go at *now*: it may spend the
  // copy kept in reserve.
  pagehideMaySpendReserve(now = this.now()) {
    return this.isReserveCopyDue(now);
  }

  // Whether a copy the party must hear at once may spend the reserve at
  // *now*: the copy that starts a new hosting stint (the host played from a
  // guest's save), which every guest compares its own copy against. A
  // pagehide within 30 s of it may then find no copy left (the next refill),
  // and the guests keep the copy from the start of the stint.
  isReserveCopyDue(now = this.now()) {
    return !this.isStopped && this.hasAllowanceFor(1, now);
  }

  // This page holds no world it may send as the room's (its adoption was
  // refused): no copy goes, and a held copy is dropped, not sent later.
  stopSending() {
    this.isStopped = true;
    this.isWaiting = false;
  }

  // This page holds the room's world again (it adopted it, or hosts its own):
  // copies go as the allowance lets them.
  resumeSending() {
    this.isStopped = false;
  }

  // True between stopSending() and resumeSending().
  isSendingStopped() { return this.isStopped; }
}

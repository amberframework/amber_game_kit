// Copies never replace each other without a tap (design 5.4): the page side
// of the copy exchange between a joining phone and the host.
//
//   1. A phone seated as a guest sends `copy_report` (world id, change count,
//      stints and when it was written) for its newest save of the room's world.
//   2. The host compares that copy with its own through the rules export
//      `_compare_copies`. For a `descendant` (the guest is ahead) or a
//      `branch`, the host page is asked: "<player> has a save of this
//      adventure from <date> with <n> more changes. Play from theirs?"
//   3. On the host's tap the host sends that guest alone `copy_request`
//      "send"; the guest answers with `copy_offer` (its whole envelope) and the
//      host page loads it, keeping its own copy as an other-branch entry
//      (DeviceSaves#startFromOfferedCopy). On a decline the host sends "keep"
//      and the guest keeps its copy as an other-branch entry; the host's
//      phone receives nothing.
//
// The same, an older copy (`ancestor`) or another world asks nothing: the
// guest's copy is refreshed by the next party copy. A guest page also hears,
// through onNewerCopy, whenever it keeps a copy the room's party copy does not
// descend from, so it can offer "Save to file" meanwhile.
import { sha256Hex } from "./device_saves.js";

export const COPY_REPORT = "copy_report";
export const COPY_REQUEST = "copy_request";
export const COPY_OFFER = "copy_offer";
export const SEND_YOUR_COPY = "send";
export const KEEP_YOUR_COPY = "keep";
// The relay's copy_report limit (MessageKindSet::SAVE_ENVELOPE_ALLOWANCE_BYTES).
export const MAX_COPY_REPORT_BYTES = 4096;
// The relations (the guest's copy against the host's) the host is asked about.
export const LIST_OF_ASKING_RELATIONS = Object.freeze(["descendant", "branch"]);

const WORLD_IDENTIFIER_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;

function isCount(value) {
  return Number.isSafeInteger(value) && value >= 0;
}

function isStint(stint) {
  return Boolean(stint) && typeof stint.stint_identifier === "string" && stint.stint_identifier.length > 0 && isCount(stint.first_change_count);
}

// What a copy_report carries of *envelope*.
export function copyReportFor(envelope) {
  return {
    world_identifier: envelope.world_identifier,
    change_count: envelope.change_count,
    list_of_hosting_stints: envelope.list_of_hosting_stints,
    written_at_unix_ms: envelope.written_at_unix_ms,
  };
}

// A copy_report body as a report, or null when it is not a well-formed one.
export function readCopyReport(body) {
  let report;
  try { report = JSON.parse(body); } catch { return null; }
  if (!report || typeof report.world_identifier !== "string" || !WORLD_IDENTIFIER_PATTERN.test(report.world_identifier)) return null;
  if (!isCount(report.change_count) || !isCount(report.written_at_unix_ms)) return null;
  if (!Array.isArray(report.list_of_hosting_stints) || !report.list_of_hosting_stints.every(isStint)) return null;
  return copyReportFor(report);
}

// The guest's reported copy as an envelope the rules compare: the report's
// history over the host's envelope (the comparison reads only the history).
function envelopeOfReport(report, hostEnvelope) {
  return { ...hostEnvelope, ...report };
}

// A copy_offer body as an envelope, or null when its world does not match its sha256.
async function readOfferedEnvelope(body) {
  let envelope;
  try { envelope = JSON.parse(body); } catch { return { outcome: "refused_unreadable" }; }
  if (!envelope || typeof envelope.world_json !== "string" || typeof envelope.world_sha256 !== "string" || !readCopyReport(JSON.stringify(copyReportFor(envelope)))) {
    return { outcome: "refused_unreadable" };
  }
  if ((await sha256Hex(envelope.world_json)) !== envelope.world_sha256.toLowerCase()) return { outcome: "refused_sha_mismatch" };
  return { outcome: "readable", envelope };
}

// The question the host is asked (design 5.4).
export function copyQuestion({ playerLabel, date, changesAhead }) {
  if (changesAhead > 0) {
    return `${playerLabel} has a save of this adventure from ${date} with ${changesAhead} more ${changesAhead === 1 ? "change" : "changes"}. Play from theirs?`;
  }
  return `${playerLabel} has a different save of this adventure from ${date}. Play from theirs?`;
}

function defaultFormatDate(ms) {
  return new Date(ms).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
}

export class CopyExchange {
  // link: the page's RelayLink; deviceSaves: its DeviceSaves (whose compare
  // is the rules export); isHost(): whether this page hosts now;
  // hostEnvelope(): the host's world as a SaveEnvelope now.
  // onAsk({ playerId, text, relation, changesAhead, writtenAtMs, accept, decline }):
  //   the host page shows the question; accept() and decline() answer it.
  // onOffer(envelope, { playerId }): the host page loads the offered copy.
  // onCopyKept(record): the guest's copy was kept as an other-branch entry.
  // onNewerCopy(record | null): the guest keeps a copy the room's party copy
  //   does not descend from (record), or no longer does (null).
  constructor({ link, deviceSaves, isHost, hostEnvelope, onAsk = () => {}, onOffer = () => {}, onCopyKept = () => {},
    onNewerCopy = () => {}, playerLabel = (playerId) => playerId, formatDate = defaultFormatDate }) {
    this.link = link;
    this.deviceSaves = deviceSaves;
    this.isHost = isHost;
    this.hostEnvelope = hostEnvelope;
    this.onAsk = onAsk;
    this.onOffer = onOffer;
    this.onCopyKept = onCopyKept;
    this.onNewerCopy = onNewerCopy;
    this.playerLabel = playerLabel;
    this.formatDate = formatDate;
    // Host: per guest player id, "asked" or "accepted".
    this.answerByPlayerId = new Map();
    // Guest: the save it reported, which a copy_request is about.
    this.reportedSaveId = null;
    this.working = Promise.resolve();
  }

  // Listens for the three kinds on the link.
  attach() {
    this.link.on(COPY_REPORT, (envelope) => this.queue(() => this.copyReported(envelope)));
    this.link.on(COPY_REQUEST, (envelope) => this.queue(() => this.copyRequested(envelope)));
    this.link.on(COPY_OFFER, (envelope) => this.queue(() => this.offerArrived(envelope)));
    return this;
  }

  queue(work) {
    this.working = this.working.then(work).catch((error) => console.warn("copy exchange", error));
    return this.working;
  }

  // Answers once every message heard so far is handled.
  settled() { return this.working; }

  // --- The joining phone (guest) ---

  // Sends copy_report for this phone's newest save of *worldIdentifier*.
  // Answers the reported save record, or null when there is none to report.
  async reportCopy(worldIdentifier) {
    const record = await this.deviceSaves.findNewestSaveOfWorld(worldIdentifier);
    this.reportedSaveId = record ? record.save_id : null;
    if (!record) return null;
    const body = JSON.stringify(copyReportFor(record.save_envelope));
    if (body.length > MAX_COPY_REPORT_BYTES) return null;
    this.link.send(COPY_REPORT, { body });
    return record;
  }

  async copyRequested(envelope) {
    if (this.isHost() || !this.reportedSaveId) return "ignored";
    let answer = null;
    try { answer = JSON.parse(envelope.body).answer; } catch { return "ignored"; }
    const record = await this.deviceSaves.getSave(this.reportedSaveId);
    if (!record) return "ignored";
    if (answer === SEND_YOUR_COPY) {
      this.link.send(COPY_OFFER, { body: JSON.stringify(record.save_envelope) });
      return "offered";
    }
    if (answer === KEEP_YOUR_COPY) {
      this.reportedSaveId = null;
      const kept = await this.deviceSaves.keepAsOtherBranch(record.save_id);
      this.onCopyKept(kept);
      return "kept";
    }
    return "ignored";
  }

  // A guest heard the room's party copy: tells the page whether it keeps a
  // copy of that world the party copy does not descend from.
  async partyCopyArrived(partyEnvelope) {
    const saveId = this.reportedSaveId;
    const record = saveId ? await this.deviceSaves.getSave(saveId) : await this.deviceSaves.findNewestSaveOfWorld(partyEnvelope.world_identifier);
    let newer = null;
    if (record && !record.is_other_branch && record.save_envelope.world_identifier === partyEnvelope.world_identifier) {
      const relation = await this.deviceSaves.compare(record.save_envelope, partyEnvelope);
      if (LIST_OF_ASKING_RELATIONS.includes(relation)) newer = record;
    }
    this.onNewerCopy(newer);
    return newer;
  }

  // --- The host ---

  async copyReported(envelope) {
    if (!this.isHost()) return "ignored";
    const report = readCopyReport(envelope.body);
    const own = this.hostEnvelope();
    if (!report || !own || report.world_identifier !== own.world_identifier) return "ignored";
    const relation = await this.deviceSaves.compare(envelopeOfReport(report, own), own);
    if (!LIST_OF_ASKING_RELATIONS.includes(relation)) return relation;
    const playerId = envelope.player_id;
    this.answerByPlayerId.set(playerId, "asked");
    const changesAhead = Math.max(0, report.change_count - own.change_count);
    this.onAsk({
      playerId, relation, changesAhead, writtenAtMs: report.written_at_unix_ms,
      text: copyQuestion({ playerLabel: this.playerLabel(playerId), date: this.formatDate(report.written_at_unix_ms), changesAhead }),
      accept: () => this.answer(playerId, true),
      decline: () => this.answer(playerId, false),
    });
    return relation;
  }

  // The host's tap on the question about *playerId*'s copy. Answers false
  // when that question was already answered.
  answer(playerId, isAccepted) {
    if (this.answerByPlayerId.get(playerId) !== "asked") return false;
    if (isAccepted) this.answerByPlayerId.set(playerId, "accepted");
    else this.answerByPlayerId.delete(playerId);
    this.link.send(COPY_REQUEST, { to_player_id: playerId, body: JSON.stringify({ answer: isAccepted ? SEND_YOUR_COPY : KEEP_YOUR_COPY }) });
    return true;
  }

  // A copy_offer reached the host. It is loaded only after the host's tap
  // for that player, once, and only when its world matches its sha256 and it
  // is still not the same as or older than the host's copy. Answers
  // "loaded", "not_asked_for", "refused_unreadable", "refused_sha_mismatch",
  // "refused_other_world" or "refused_not_newer".
  async offerArrived(envelope) {
    const playerId = envelope.player_id;
    if (!this.isHost() || this.answerByPlayerId.get(playerId) !== "accepted") return "not_asked_for";
    this.answerByPlayerId.delete(playerId);
    const offered = await readOfferedEnvelope(envelope.body);
    if (offered.outcome !== "readable") return offered.outcome;
    const own = this.hostEnvelope();
    if (!own || offered.envelope.world_identifier !== own.world_identifier) return "refused_other_world";
    if (!LIST_OF_ASKING_RELATIONS.includes(await this.deviceSaves.compare(offered.envelope, own))) return "refused_not_newer";
    await this.onOffer(offered.envelope, { playerId });
    return "loaded";
  }
}

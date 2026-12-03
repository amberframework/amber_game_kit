// Copies never replace each other without a tap (design 5.4): the page side
// of the copy exchange between a joining phone and the host.
//
//   1. A phone seated as a guest sends `copy_report` (world id, change count,
//      stints and when it was written) for its newest copy of the room's
//      world: the newest of its saves and the party copies it holds.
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

// What the host page shows when an offered copy is refused (review 8, R8-1).
export const REFUSAL_MESSAGE_BY_OUTCOME = Object.freeze({
  refused_newer_version: "That save is from a newer version; refresh to update",
  refused_other_game: "That save is for a different game",
  refused_unreadable: "That save could not be read",
  refused_sha_mismatch: "That save could not be read",
  refused_other_world: "That save is of a different adventure",
  refused_not_newer: "That save is not newer than yours",
  refused_not_reported: "That save is not the one they reported",
});

export function refusalMessage(outcome) {
  return REFUSAL_MESSAGE_BY_OUTCOME[outcome] || REFUSAL_MESSAGE_BY_OUTCOME.refused_unreadable;
}

function historyKey(copy) {
  return JSON.stringify([copy.world_identifier, copy.change_count,
    copy.list_of_hosting_stints.map((stint) => [stint.stint_identifier, stint.first_change_count])]);
}

// True when *report* and *other* hold the same history: world id, change
// count and hosting stints (review 8, R8-m2).
function isSameHistory(report, other) {
  return historyKey(report) === historyKey(other);
}

// Why the host rules would refuse *offered* before loading it: another game,
// or a kit or game format newer than the host build writes (*own* is the
// host's envelope, written by its rules). Null when neither.
function formatRefusal(offered, own) {
  if (offered.game_identifier !== own.game_identifier) return "refused_other_game";
  if (!isCount(offered.kit_format_version) || !isCount(offered.game_format_version)) return "refused_unreadable";
  if (offered.kit_format_version > own.kit_format_version || offered.game_format_version > own.game_format_version) return "refused_newer_version";
  return null;
}

// The host page's questions with *question* in: it replaces the waiting
// question about the same player, else joins the end (review 8, R8-m1).
export function withQuestion(listOfQuestions, question) {
  const index = listOfQuestions.findIndex((waiting) => waiting.playerId === question.playerId);
  if (index < 0) return [...listOfQuestions, question];
  return listOfQuestions.map((waiting, at) => (at === index ? question : waiting));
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
  // onOffer(envelope, { playerId }): the host page loads the offered copy; it
  //   answers a refused_ outcome when its rules refuse the copy.
  // onRefused(outcome, { playerId, message }): an accepted offer was refused.
  // onCopyKept(record): the guest's copy was kept as an other-branch entry.
  // onNewerCopy(record | null): the guest keeps a copy the room's party copy
  //   does not descend from (record), or no longer does (null).
  constructor({ link, deviceSaves, isHost, hostEnvelope, onAsk = () => {}, onOffer = () => {}, onRefused = () => {}, onCopyKept = () => {},
    onNewerCopy = () => {}, playerLabel = (playerId) => playerId, formatDate = defaultFormatDate }) {
    this.link = link;
    this.deviceSaves = deviceSaves;
    this.isHost = isHost;
    this.hostEnvelope = hostEnvelope;
    this.onAsk = onAsk;
    this.onOffer = onOffer;
    this.onRefused = onRefused;
    this.onCopyKept = onCopyKept;
    this.onNewerCopy = onNewerCopy;
    this.playerLabel = playerLabel;
    this.formatDate = formatDate;
    // Host: per guest player id, { state: "asked" | "accepted", report }: the
    // one waiting question, or the accepted answer, about the copy that
    // player reported (review 8, R8-m1 and R8-m2).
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

  // Sends copy_report for this phone's newest copy of *worldIdentifier*, a
  // save or a party copy (DeviceSaves#findNewestSaveOfWorld). Answers the
  // reported record, or null when there is none to report.
  async reportCopy(worldIdentifier) {
    const record = await this.deviceSaves.findNewestSaveOfWorld(worldIdentifier);
    this.reportedSaveId = record ? record.save_id : null;
    if (!record) return null;
    const body = JSON.stringify(copyReportFor(record.save_envelope));
    if (new TextEncoder().encode(body).length > MAX_COPY_REPORT_BYTES) {
      console.warn(`copy report not sent: over ${MAX_COPY_REPORT_BYTES} bytes`);
      return null;
    }
    this.link.send(COPY_REPORT, { body });
    return record;
  }

  async copyRequested(envelope) {
    if (this.isHost() || !this.reportedSaveId) return "ignored";
    let answer = null;
    try { answer = JSON.parse(envelope.body).answer; } catch { return "ignored"; }
    const found = await this.deviceSaves.findSaveOrPartyCopy(this.reportedSaveId);
    if (!found) return "ignored";
    const record = found.record;
    if (answer === SEND_YOUR_COPY) {
      this.link.send(COPY_OFFER, { body: JSON.stringify(record.save_envelope) });
      return "offered";
    }
    if (answer === KEEP_YOUR_COPY) {
      this.reportedSaveId = null;
      // A declined party copy becomes an other-branch save, so it is listed
      // with the other branches and not reported again.
      const kept = found.isPartyCopy ? await this.deviceSaves.keepPartyCopyAsOtherBranch(record.save_id) : await this.deviceSaves.keepAsOtherBranch(record.save_id);
      if (!kept) return "ignored";
      this.onCopyKept(kept);
      return "kept";
    }
    return "ignored";
  }

  // A guest heard the room's party copy: tells the page whether it keeps a
  // copy of that world the party copy does not descend from.
  async partyCopyArrived(partyEnvelope) {
    const saveId = this.reportedSaveId;
    const found = saveId ? await this.deviceSaves.findSaveOrPartyCopy(saveId) : null;
    const record = saveId ? (found && found.record) : await this.deviceSaves.findNewestSaveOfWorld(partyEnvelope.world_identifier);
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
    // One waiting question per player: a later report replaces it. A report
    // of the copy the host already accepted leaves that answer as it is.
    const before = this.answerByPlayerId.get(playerId);
    if (before && before.state === "accepted" && isSameHistory(report, before.report)) return relation;
    this.answerByPlayerId.set(playerId, { state: "asked", report });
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
    const waiting = this.answerByPlayerId.get(playerId);
    if (!waiting || waiting.state !== "asked") return false;
    if (isAccepted) this.answerByPlayerId.set(playerId, { state: "accepted", report: waiting.report });
    else this.answerByPlayerId.delete(playerId);
    this.link.send(COPY_REQUEST, { to_player_id: playerId, body: JSON.stringify({ answer: isAccepted ? SEND_YOUR_COPY : KEEP_YOUR_COPY }) });
    return true;
  }

  // The question about *playerId*'s copy no longer stands (the player left).
  forgetPlayer(playerId) { this.answerByPlayerId.delete(playerId); }

  // No question stands (this page stopped hosting).
  forgetAll() { this.answerByPlayerId.clear(); }

  // A copy_offer reached the host. It is loaded only after the host's tap
  // for that player, once, and only when it is the copy that player reported,
  // its world matches its sha256, the host rules read its game and formats,
  // and it is still not the same as or older than the host's copy. Answers
  // "loaded", "not_asked_for", "refused_unreadable", "refused_sha_mismatch",
  // "refused_not_reported", "refused_other_world", "refused_other_game",
  // "refused_newer_version", "refused_not_newer", or the refused_ outcome
  // onOffer answers. Every refusal also reaches onRefused with its message.
  async offerArrived(envelope) {
    const playerId = envelope.player_id;
    const accepted = this.answerByPlayerId.get(playerId);
    if (!this.isHost() || !accepted || accepted.state !== "accepted") return "not_asked_for";
    this.answerByPlayerId.delete(playerId);
    const outcome = await this.offerOutcome(envelope.body, accepted.report, playerId);
    if (outcome !== "loaded") this.onRefused(outcome, { playerId, message: refusalMessage(outcome) });
    return outcome;
  }

  async offerOutcome(body, report, playerId) {
    const offered = await readOfferedEnvelope(body);
    if (offered.outcome !== "readable") return offered.outcome;
    if (!isSameHistory(report, offered.envelope)) return "refused_not_reported";
    const own = this.hostEnvelope();
    if (!own || offered.envelope.world_identifier !== own.world_identifier) return "refused_other_world";
    const refusal = formatRefusal(offered.envelope, own);
    if (refusal) return refusal;
    if (!LIST_OF_ASKING_RELATIONS.includes(await this.deviceSaves.compare(offered.envelope, own))) return "refused_not_newer";
    const answer = await this.onOffer(offered.envelope, { playerId });
    return typeof answer === "string" && answer.startsWith("refused_") ? answer : "loaded";
  }
}

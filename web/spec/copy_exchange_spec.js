import { describe, it, expect } from "./support/runner.js";
import { DeviceSaves, newSaveId, sha256Hex } from "../kit/device_saves.js";
import {
  CopyExchange, copyReportFor, readCopyReport, copyQuestion, withQuestion, COPY_REPORT, COPY_REQUEST, COPY_OFFER, SEND_YOUR_COPY, KEEP_YOUR_COPY,
} from "../kit/copy_exchange.js";
import { compareCopiesForSpecs } from "./support/compare_copies.js";

let databaseCounter = 0;

async function openSaves() {
  databaseCounter += 1;
  return DeviceSaves.open({
    game: "quest", compareCopies: compareCopiesForSpecs, databaseName: `amber_game_kit_copy_spec_${Date.now()}_${databaseCounter}`,
    storage: { persist: () => Promise.resolve(true) },
  });
}

async function envelope({ worldIdentifier = "w-1", changeCount = 1, stints = [["a", 0], ["c", 1]], world = { use_count: 1 } } = {}) {
  const worldJson = JSON.stringify(world);
  return {
    kit_format_version: 1, game_identifier: "quest", game_format_version: 1, room_code: "BCDF",
    world_identifier: worldIdentifier, change_count: changeCount,
    list_of_hosting_stints: stints.map(([stintIdentifier, firstChangeCount]) => ({ stint_identifier: stintIdentifier, first_change_count: firstChangeCount })),
    written_at_unix_ms: Date.UTC(2026, 11, 1, 9, 30), world_sha256: await sha256Hex(worldJson), world_json: worldJson,
  };
}

// A stand-in for RelayLink: records what the page sends, and plays the relay's
// delivery (the sender's player id) into the handlers a CopyExchange attached.
function fakeLink() {
  const link = {
    listOfSent: [],
    handlers: new Map(),
    on(kind, handler) { this.handlers.set(kind, handler); },
    send(kind, fields = {}) { this.listOfSent.push({ kind, ...fields }); },
    deliver(kind, fields) { return this.handlers.get(kind)({ kind, ...fields }); },
    sentOf(kind) { return this.listOfSent.filter((message) => message.kind === kind); },
  };
  return link;
}

async function phone({ role, hostEnvelope = null, offerAnswer = undefined }) {
  const deviceSaves = await openSaves();
  const link = fakeLink();
  const heard = { listOfQuestions: [], listOfOffers: [], listOfKept: [], listOfNewerCopies: [], listOfRefusals: [] };
  const exchange = new CopyExchange({
    link, deviceSaves,
    isHost: () => role === "host",
    hostEnvelope: () => hostEnvelope,
    onAsk: (question) => heard.listOfQuestions.push(question),
    onOffer: (offered, details) => { heard.listOfOffers.push([offered, details]); return offerAnswer; },
    onRefused: (outcome, details) => heard.listOfRefusals.push([outcome, details.playerId, details.message]),
    onCopyKept: (record) => heard.listOfKept.push(record),
    onNewerCopy: (record) => heard.listOfNewerCopies.push(record),
    playerLabel: (playerId) => `Player ${playerId}`,
    formatDate: (ms) => new Date(ms).toISOString().slice(0, 10),
  });
  exchange.attach();
  return { deviceSaves, link, heard, exchange };
}

async function keepSave(deviceSaves, saveEnvelope) {
  const record = { save_id: newSaveId(), room_code: "BCDF", list_of_former_room_codes: [], save_envelope: saveEnvelope };
  await deviceSaves.putSave(record);
  return record;
}

describe("copy_exchange", () => {
  it("reports a joining phone's newest copy of the room's world: world id, change count, stints and date", async () => {
    const guest = await phone({ role: "guest" });
    const newer = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    await keepSave(guest.deviceSaves, newer);
    await guest.exchange.reportCopy("w-1");
    const [report] = guest.link.sentOf(COPY_REPORT);
    expect(JSON.parse(report.body)).toEqual(copyReportFor(newer));
    expect(Object.keys(JSON.parse(report.body)).sort()).toEqual(["change_count", "list_of_hosting_stints", "world_identifier", "written_at_unix_ms"]);
    guest.deviceSaves.close();
  });

  it("reports the newest of the guest's save and its party copies, and offers or keeps a party copy it reported (kit issue #11 item 3)", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    const guest = await phone({ role: "guest" });
    await keepSave(guest.deviceSaves, await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }));
    const party = await envelope({ changeCount: 6, stints: [["a", 0], ["b", 1]] });
    await guest.deviceSaves.putPartyCopy({ save_id: "party-w-1", room_code: "BCDF", list_of_former_room_codes: [], save_envelope: party });
    const reported = await guest.exchange.reportCopy("w-1");
    expect(reported.save_id).toBe("party-w-1");
    const [report] = guest.link.sentOf(COPY_REPORT);
    expect(JSON.parse(report.body)).toEqual(copyReportFor(party));
    // The host asks; on "send" the guest offers the party copy it reported.
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: report.body });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions.length).toBe(1);
    guest.link.deliver(COPY_REQUEST, { player_id: "p-host", body: JSON.stringify({ answer: SEND_YOUR_COPY }) });
    await guest.exchange.settled();
    expect(JSON.parse(guest.link.sentOf(COPY_OFFER)[0].body)).toEqual(party);
    // On "keep" the party copy becomes an other-branch save, listed with the
    // other branches; it leaves the party copies and is never reported again
    // (review of PR #13, M1).
    guest.link.deliver(COPY_REQUEST, { player_id: "p-host", body: JSON.stringify({ answer: KEEP_YOUR_COPY }) });
    await guest.exchange.settled();
    const [kept] = guest.heard.listOfKept;
    expect([kept.is_other_branch, kept.save_envelope]).toEqual([true, party]);
    expect(await guest.deviceSaves.getPartyCopy("party-w-1")).toBeNull();
    expect((await guest.deviceSaves.listOfOtherBranches()).map((record) => record.save_id)).toEqual([kept.save_id]);
    // The next welcome (a reconnect, a return from the back/forward cache, a
    // reload) reports the guest's own save, the host's copy, so nothing is asked.
    const second = await guest.exchange.reportCopy("w-1");
    expect(second.save_envelope.change_count).toBe(1);
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: guest.link.sentOf(COPY_REPORT)[1].body });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions.length).toBe(1);
    host.deviceSaves.close();
    guest.deviceSaves.close();
  });

  it("answers a keep for a party copy that is already gone with nothing kept (review of PR #13, P4)", async () => {
    const guest = await phone({ role: "guest" });
    const party = await envelope({ changeCount: 6, stints: [["a", 0], ["b", 1]] });
    await guest.deviceSaves.putPartyCopy({ save_id: "party-w-1", room_code: "BCDF", list_of_former_room_codes: [], save_envelope: party });
    await guest.exchange.reportCopy("w-1");
    // Both moves are queued; the second finds the copy gone and keeps nothing.
    const [first, second] = await Promise.all([
      guest.deviceSaves.keepPartyCopyAsOtherBranch("party-w-1"), guest.deviceSaves.keepPartyCopyAsOtherBranch("party-w-1"),
    ]);
    expect([first.is_other_branch, second]).toEqual([true, null]);
    expect((await guest.deviceSaves.listOfOtherBranches()).length).toBe(1);
    expect(await guest.deviceSaves.listOfPartyCopies()).toEqual([]);
    expect(await guest.exchange.copyRequested({ body: JSON.stringify({ answer: KEEP_YOUR_COPY }) })).toBe("ignored");
    expect(guest.heard.listOfKept).toEqual([]);
    guest.deviceSaves.close();
  });

  it("answers ignored and keeps nothing when the party copy is moved away between finding it and keeping it (review of PR #13, Q3)", async () => {
    const guest = await phone({ role: "guest" });
    const party = await envelope({ changeCount: 6, stints: [["a", 0], ["b", 1]] });
    await guest.deviceSaves.putPartyCopy({ save_id: "party-w-1", room_code: "BCDF", list_of_former_room_codes: [], save_envelope: party });
    await guest.exchange.reportCopy("w-1");
    // The copy is found, then another keep moves it before this one runs.
    const findSaveOrPartyCopy = guest.deviceSaves.findSaveOrPartyCopy.bind(guest.deviceSaves);
    let movedAway = null;
    guest.deviceSaves.findSaveOrPartyCopy = async (saveId) => {
      const found = await findSaveOrPartyCopy(saveId);
      movedAway = await guest.deviceSaves.keepPartyCopyAsOtherBranch("party-w-1");
      return found;
    };
    expect(await guest.exchange.copyRequested({ body: JSON.stringify({ answer: KEEP_YOUR_COPY }) })).toBe("ignored");
    expect(movedAway.is_other_branch).toBe(true);
    expect(guest.heard.listOfKept).toEqual([]);
    expect((await guest.deviceSaves.listOfOtherBranches()).length).toBe(1);
    guest.deviceSaves.close();
  });

  it("stores a newer party copy and keeps the copy in its place in call order, so the world ends up in exactly one store (review of PR #13, Q3)", async () => {
    for (let round = 0; round < 5; round += 1) {
      const guest = await phone({ role: "guest" });
      const party = await envelope({ changeCount: 6, stints: [["a", 0], ["b", 1]] });
      const newer = await envelope({ changeCount: 9, stints: [["a", 0], ["b", 1]], world: { use_count: 9 } });
      await guest.deviceSaves.putPartyCopy({ save_id: "party-w-1", room_code: "BCDF", list_of_former_room_codes: [], save_envelope: party });
      // Both start together; the keep is called second, so it moves the newer copy.
      const storing = guest.deviceSaves.putPartyCopy({ save_id: "party-w-1", room_code: "BCDF", list_of_former_room_codes: [], save_envelope: newer });
      const keeping = guest.deviceSaves.keepPartyCopyAsOtherBranch("party-w-1");
      const [stored, kept] = await Promise.all([storing, keeping]);
      expect([round, stored.outcome, kept.save_envelope.change_count]).toEqual([round, "replaced", 9]);
      expect([round, (await guest.deviceSaves.listOfPartyCopies()).length, (await guest.deviceSaves.listOfOtherBranches()).length]).toEqual([round, 0, 1]);
      guest.deviceSaves.close();
    }
  });

  it("sends no report for a world the phone keeps no save of", async () => {
    const guest = await phone({ role: "guest" });
    await keepSave(guest.deviceSaves, await envelope({ worldIdentifier: "w-other" }));
    expect(await guest.exchange.reportCopy("w-1")).toBeNull();
    expect(guest.link.listOfSent).toEqual([]);
    guest.deviceSaves.close();
  });

  it("reads only well-formed reports", () => {
    expect(readCopyReport("not json")).toBeNull();
    expect(readCopyReport(JSON.stringify({ world_identifier: "w-1", change_count: -1, list_of_hosting_stints: [], written_at_unix_ms: 1 }))).toBeNull();
    expect(readCopyReport(JSON.stringify({ world_identifier: "w-1", change_count: 2, list_of_hosting_stints: [{ stint_identifier: 7 }], written_at_unix_ms: 1 }))).toBeNull();
    expect(readCopyReport(JSON.stringify({ world_identifier: "w-1", change_count: 2, list_of_hosting_stints: [{ stint_identifier: "a", first_change_count: 0 }], written_at_unix_ms: 1 })).change_count).toBe(2);
  });

  it("asks the host when a guest's copy is a descendant of the room's world", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0]] }) });
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }))) });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions.length).toBe(1);
    const [question] = host.heard.listOfQuestions;
    expect([question.playerId, question.relation, question.changesAhead]).toEqual(["p-phone", "descendant", 2]);
    expect(question.text).toBe("Player p-phone has a save of this adventure from 2026-12-01 with 2 more changes. Play from theirs?");
    host.deviceSaves.close();
  });

  it("asks the host for a branch too (the R7-1 case: the host reopened from an older save)", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }))) });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions.map((question) => question.relation)).toEqual(["branch"]);
    host.deviceSaves.close();
  });

  it("asks nothing for the same copy, an older one, another world, or on a guest's page", async () => {
    const hostEnvelope = await envelope({ changeCount: 5, stints: [["a", 0], ["c", 1]] });
    const host = await phone({ role: "host", hostEnvelope });
    for (const report of [hostEnvelope, await envelope({ changeCount: 3, stints: [["a", 0], ["c", 1]] }), await envelope({ worldIdentifier: "w-2", changeCount: 9 })]) {
      host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(report)) });
    }
    await host.exchange.settled();
    expect(host.heard.listOfQuestions).toEqual([]);
    const guest = await phone({ role: "guest", hostEnvelope });
    guest.link.deliver(COPY_REPORT, { player_id: "p-other", body: JSON.stringify(copyReportFor(await envelope({ changeCount: 9, stints: [["a", 0], ["c", 1], ["d", 6]] }))) });
    await guest.exchange.settled();
    expect(guest.heard.listOfQuestions).toEqual([]);
    host.deviceSaves.close();
    guest.deviceSaves.close();
  });

  it("on the host's tap, asks that guest alone for its copy and loads the offer it sends", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    const guest = await phone({ role: "guest" });
    const newer = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]], world: { use_count: 3 } });
    await keepSave(guest.deviceSaves, newer);
    await guest.exchange.reportCopy("w-1");
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: guest.link.sentOf(COPY_REPORT)[0].body });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions[0].accept()).toBe(true);
    const [request] = host.link.sentOf(COPY_REQUEST);
    expect([request.to_player_id, JSON.parse(request.body).answer]).toEqual(["p-phone", SEND_YOUR_COPY]);
    guest.link.deliver(COPY_REQUEST, { player_id: "p-host", body: request.body });
    await guest.exchange.settled();
    const [offer] = guest.link.sentOf(COPY_OFFER);
    expect(JSON.parse(offer.body)).toEqual(newer);
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: offer.body })).toBe("loaded");
    expect(host.heard.listOfOffers.length).toBe(1);
    expect(host.heard.listOfOffers[0][0]).toEqual(newer);
    expect(host.heard.listOfOffers[0][1].playerId).toBe("p-phone");
    // One offer per tap: a second one is not loaded.
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: offer.body })).toBe("not_asked_for");
    host.deviceSaves.close();
    guest.deviceSaves.close();
  });

  it("loads no offer the host never tapped for, and none whose world does not match its sha256", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    const newer = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(newer) })).toBe("not_asked_for");
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(newer)) });
    await host.exchange.settled();
    host.heard.listOfQuestions[0].accept();
    const tampered = { ...newer, world_json: JSON.stringify({ use_count: 999 }) };
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(tampered) })).toBe("refused_sha_mismatch");
    expect(host.heard.listOfOffers).toEqual([]);
    host.deviceSaves.close();
  });

  it("on the host's decline, the guest keeps its copy as an other-branch entry and the host receives nothing", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    const guest = await phone({ role: "guest" });
    const kept = await keepSave(guest.deviceSaves, await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }));
    await guest.exchange.reportCopy("w-1");
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: guest.link.sentOf(COPY_REPORT)[0].body });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions[0].decline()).toBe(true);
    const [request] = host.link.sentOf(COPY_REQUEST);
    expect(JSON.parse(request.body).answer).toBe(KEEP_YOUR_COPY);
    guest.link.deliver(COPY_REQUEST, { player_id: "p-host", body: request.body });
    await guest.exchange.settled();
    expect(guest.link.sentOf(COPY_OFFER)).toEqual([]);
    expect(guest.heard.listOfKept.map((record) => record.save_id)).toEqual([kept.save_id]);
    const listOfBranches = await guest.deviceSaves.listOfOtherBranches();
    expect(listOfBranches.map((record) => [record.save_id, record.save_envelope.change_count])).toEqual([[kept.save_id, 3]]);
    expect(host.heard.listOfQuestions[0].accept()).toBe(false);
    host.deviceSaves.close();
    guest.deviceSaves.close();
  });

  it("tells a guest page when it keeps a newer copy than the room's, and when it no longer does", async () => {
    const guest = await phone({ role: "guest" });
    const kept = await keepSave(guest.deviceSaves, await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] }));
    await guest.exchange.partyCopyArrived(await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }));
    await guest.exchange.partyCopyArrived(await envelope({ changeCount: 4, stints: [["a", 0], ["b", 1], ["e", 3]] }));
    expect(guest.heard.listOfNewerCopies.map((record) => record && record.save_id)).toEqual([kept.save_id, null]);
    guest.deviceSaves.close();
  });

  // The host accepted p-phone's report of *reported*; answers the host phone.
  async function hostThatAccepted(reported, { offerAnswer } = {}) {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }), offerAnswer });
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(reported)) });
    await host.exchange.settled();
    expect(host.heard.listOfQuestions[host.heard.listOfQuestions.length - 1].accept()).toBe(true);
    return host;
  }

  async function sealed(saveEnvelope) {
    return { ...saveEnvelope, world_sha256: await sha256Hex(saveEnvelope.world_json) };
  }

  it("R8-1: refuses, before the page is asked to load it, an offer of another game or a newer kit or game format, and says why", async () => {
    const newer = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    const listOfCases = [
      [{ ...newer, game_identifier: "other-game" }, "refused_other_game", "That save is for a different game"],
      [{ ...newer, kit_format_version: 2 }, "refused_newer_version", "That save is from a newer version; refresh to update"],
      [{ ...newer, game_format_version: 2 }, "refused_newer_version", "That save is from a newer version; refresh to update"],
    ];
    for (const [offered, outcome, message] of listOfCases) {
      const host = await hostThatAccepted(newer);
      expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(offered) })).toBe(outcome);
      expect(host.heard.listOfOffers).toEqual([]);
      expect(host.heard.listOfRefusals).toEqual([[outcome, "p-phone", message]]);
      host.deviceSaves.close();
    }
  });

  it("R8-1: an offer the page's rules refuse answers the page's refusal and its message", async () => {
    const newer = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    const unreadableWorld = await sealed({ ...newer, world_json: "\"not a world\"" });
    const host = await hostThatAccepted(unreadableWorld, { offerAnswer: "refused_unreadable" });
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(unreadableWorld) })).toBe("refused_unreadable");
    expect(host.heard.listOfOffers.length).toBe(1);
    expect(host.heard.listOfRefusals).toEqual([["refused_unreadable", "p-phone", "That save could not be read"]]);
    host.deviceSaves.close();
  });

  it("R8-m1: keeps one waiting question per player; a later report replaces the waiting one", async () => {
    const host = await phone({ role: "host", hostEnvelope: await envelope({ changeCount: 1, stints: [["a", 0], ["c", 1]] }) });
    const first = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    const later = await envelope({ changeCount: 4, stints: [["a", 0], ["b", 1]] });
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(first)) });
    host.link.deliver(COPY_REPORT, { player_id: "p-phone", body: JSON.stringify(copyReportFor(later)) });
    host.link.deliver(COPY_REPORT, { player_id: "p-other", body: JSON.stringify(copyReportFor(first)) });
    await host.exchange.settled();
    const listOfShown = host.heard.listOfQuestions.reduce(withQuestion, []);
    expect(listOfShown.map((question) => [question.playerId, question.changesAhead])).toEqual([["p-phone", 3], ["p-other", 2]]);
    // The replaced question answers nothing more than the one shown: one request per player.
    expect(listOfShown[0].accept()).toBe(true);
    expect(host.heard.listOfQuestions[0].accept()).toBe(false);
    expect(host.link.sentOf(COPY_REQUEST).length).toBe(1);
    // The offer of the copy first reported is not the one now accepted.
    expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(first) })).toBe("refused_not_reported");
    // A player who left has no question standing.
    host.exchange.forgetPlayer("p-other");
    expect(listOfShown[1].accept()).toBe(false);
    host.deviceSaves.close();
  });

  it("R8-m2: refuses an offer whose history differs from the report the host was shown", async () => {
    const reported = await envelope({ changeCount: 3, stints: [["a", 0], ["b", 1]] });
    for (const offered of [
      await envelope({ changeCount: 5, stints: [["a", 0], ["b", 1]] }),
      await envelope({ changeCount: 3, stints: [["a", 0], ["d", 1]] }),
    ]) {
      const host = await hostThatAccepted(reported);
      expect(await host.exchange.offerArrived({ player_id: "p-phone", body: JSON.stringify(offered) })).toBe("refused_not_reported");
      expect(host.heard.listOfOffers).toEqual([]);
      expect(host.heard.listOfRefusals.map(([outcome]) => outcome)).toEqual(["refused_not_reported"]);
      host.deviceSaves.close();
    }
  });

  it("words the question for a branch with no more changes", () => {
    expect(copyQuestion({ playerLabel: "Player p-1", date: "2026-12-01", changesAhead: 0 }))
      .toBe("Player p-1 has a different save of this adventure from 2026-12-01. Play from theirs?");
    expect(copyQuestion({ playerLabel: "Player p-1", date: "2026-12-01", changesAhead: 1 }))
      .toBe("Player p-1 has a save of this adventure from 2026-12-01 with 1 more change. Play from theirs?");
  });
});

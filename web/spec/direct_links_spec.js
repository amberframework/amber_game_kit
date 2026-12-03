import { describe, it, expect } from "./support/runner.js";
import {
  DirectLinks, DIRECT_CONNECT_WINDOW_MS, CONNECT_TIMEOUT_MS, RECONNECT_AFTER_LOSS_MS, MAX_RECONNECTS_AFTER_LOSS, RETIRE_DRAIN_MS,
  LINK_FEATURES, DIRECT_LINK_SIGNAL_KIND,
} from "../kit/direct_links.js";

// Ports Woodshop tooling/ice_order_check.mjs (56 checks) onto the kit's
// DirectLinks, with a recording RTCPeerConnection, a recording relay link and
// a hand-driven clock, on both the host's side and the screen's side:
//   - a link starts with the STUN entries only; the direct window starts when
//     the answer applies; TURN joins by setConfiguration and an ICE restart
//     after the window or on an ICE failure, or by a fresh connection when the
//     browser cannot restart; a stale answer is ignored;
//   - a screen whose ICE fails keeps its connection for the host's restart;
//   - a TURN link gets direct probes, at most MAX_RECONNECTS_AFTER_LOSS per
//     screen; the host alone retires the TURN link after its buffers drain,
//     replaying unconfirmed messages on the new channel, and the screen moves
//     when that close arrives (or the host's first message on the probe), with
//     no WebSocket report between;
//   - a page from before TURN came last (no `features`) gets no restart and
//     no probe, the TURN entries from the start and a relay-only retry.
// Where Woodshop sent rtc_offer / rtc_answer / rtc_candidate, the kit sends
// one `direct_link_signal` kind with body {signal, data}; the recording link
// decodes it back to the step it carries.

// ---------- a clock driven by hand ----------

// Replaces setTimeout, clearTimeout and performance.now while a scenario runs,
// so the 1.5 s window, the 4 s timeout and the probe schedule take no real time.
class HandClock {
  install() {
    this.now = 1000;
    this.sequence = 0;
    this.timerById = new Map();
    this.realSetTimeout = globalThis.setTimeout;
    this.realClearTimeout = globalThis.clearTimeout;
    globalThis.setTimeout = (callback, ms = 0, ...listOfArguments) => {
      this.sequence += 1;
      this.timerById.set(this.sequence, { dueAt: this.now + Math.max(0, Number(ms) || 0), sequence: this.sequence, callback, listOfArguments });
      return this.sequence;
    };
    globalThis.clearTimeout = (id) => { this.timerById.delete(id); };
    performance.now = () => this.now;
  }

  uninstall() {
    globalThis.setTimeout = this.realSetTimeout;
    globalThis.clearTimeout = this.realClearTimeout;
    delete performance.now;
  }

  // Lets every promise chain the last step started run to its end.
  async settle() {
    for (let round = 0; round < 60; round += 1) await null;
  }

  // Moves the clock on by `ms`, firing each timer that falls due on the way, in order.
  async advance(ms) {
    const target = this.now + ms;
    await this.settle();
    for (;;) {
      let next = null;
      for (const [id, timer] of this.timerById) {
        if (timer.dueAt > target) continue;
        if (!next || timer.dueAt < next.timer.dueAt || (timer.dueAt === next.timer.dueAt && timer.sequence < next.timer.sequence)) next = { id, timer };
      }
      if (!next) break;
      this.timerById.delete(next.id);
      this.now = next.timer.dueAt;
      next.timer.callback(...next.timer.listOfArguments);
      await this.settle();
    }
    this.now = target;
    await this.settle();
  }
}

const clock = new HandClock();
const pause = (ms) => clock.advance(ms);

// ---------- a recording RTCPeerConnection ----------

class RecordingChannel {
  constructor(label, options = {}) {
    this.label = label;
    this.ordered = options.ordered !== false;
    this.readyState = "connecting";
    this.bufferedAmount = 0;
    this.listOfSent = [];
  }
  send(text) { this.listOfSent.push(text); }
  close() { this.readyState = "closed"; }
  open() { this.readyState = "open"; this.onopen && this.onopen(); }
  // The other end closed it.
  remoteClose() { this.readyState = "closed"; this.onclose && this.onclose(); }
}

class RecordingPeerConnection {
  static listOfConnections = [];
  constructor(configuration) {
    this.configuration = configuration;
    this.listOfConfigurations = [configuration];
    this.signalingState = "stable";
    this.iceConnectionState = "new";
    this.connectionState = "new";
    this.listOfChannels = [];
    this.listOfOfferOptions = [];
    this.restartCount = 0;
    this.selectedTypes = ["host", "host"];
    this.isClosed = false;
    RecordingPeerConnection.listOfConnections.push(this);
  }
  createDataChannel(label, options) { const channel = new RecordingChannel(label, options); this.listOfChannels.push(channel); return channel; }
  async createOffer(options) { this.listOfOfferOptions.push(options || {}); return { type: "offer", sdp: `offer-${this.listOfOfferOptions.length}` }; }
  async createAnswer() { return { type: "answer", sdp: "answer" }; }
  async setLocalDescription(description) {
    this.localDescription = description;
    this.signalingState = description.type === "offer" ? "have-local-offer" : "stable";
  }
  async setRemoteDescription(description) {
    this.remoteDescription = description;
    this.signalingState = description.type === "offer" ? "have-remote-offer" : "stable";
  }
  async addIceCandidate() {}
  setConfiguration(configuration) { this.configuration = configuration; this.listOfConfigurations.push(configuration); }
  getConfiguration() { return this.configuration; }
  restartIce() { this.restartCount += 1; }
  async getStats() {
    const [local, remote] = this.selectedTypes;
    return new Map([
      ["t", { type: "transport", selectedCandidatePairId: "p" }],
      ["p", { type: "candidate-pair", localCandidateId: "l", remoteCandidateId: "r" }],
      ["l", { type: "local-candidate", candidateType: local }],
      ["r", { type: "remote-candidate", candidateType: remote }],
    ]);
  }
  close() { this.isClosed = true; }
  // What the spec does to it.
  failIce() { this.connectionState = "failed"; this.onconnectionstatechange && this.onconnectionstatechange(); }
  channel(label) { return this.listOfChannels.find((channel) => channel.label === label); }
  openChannels(types) {
    if (types) this.selectedTypes = types;
    // The answering side gets its channels from the offerer, through ondatachannel.
    if (!this.listOfChannels.length && this.ondatachannel) {
      for (const label of ["positions", "game"]) {
        const channel = new RecordingChannel(label);
        this.listOfChannels.push(channel);
        this.ondatachannel({ channel });
      }
    }
    this.listOfChannels.forEach((channel) => channel.open());
  }
}

// A browser with neither restartIce nor a working setConfiguration.
class NoRestartPeerConnection extends RecordingPeerConnection {
  setConfiguration() { throw new Error("not supported"); }
}

// ---------- the relay link and the signals ----------

const STUN = { urls: ["stun:198.51.100.7:3478"] };
const TURN = { urls: ["turn:198.51.100.7:3478?transport=udp", "turn:198.51.100.7:3478?transport=tcp"], username: "u", credential: "c" };

// Records what DirectLinks sends, with each direct_link_signal decoded back
// to the step it carries (kind "rtc_offer", "rtc_answer" or "rtc_candidate").
function recordingLink() {
  return {
    listOfSent: [],
    listOfWireKinds: [],
    send(kind, message) {
      this.listOfWireKinds.push(kind);
      if (kind === DIRECT_LINK_SIGNAL_KIND) {
        const outer = JSON.parse(message.body);
        this.listOfSent.push({ kind: `rtc_${outer.signal}`, to_player_id: message.to_player_id, body: JSON.parse(outer.data) });
      } else {
        this.listOfSent.push({ kind, ...message, body: kind === "rtc_status" ? message.body : JSON.parse(message.body || "null") });
      }
      return true;
    },
  };
}

function signalEnvelope(signal, fromId, data) {
  return { kind: DIRECT_LINK_SIGNAL_KIND, player_id: fromId, body: JSON.stringify({ signal, data: JSON.stringify(data) }) };
}

function freshLinks(iceServers = [STUN, TURN]) {
  RecordingPeerConnection.listOfConnections = [];
  const link = recordingLink();
  const listOfChanges = [];
  const listOfUnsent = [];
  const direct = new DirectLinks({
    link, mode: "on", onMessage() {}, onChange: (peerId, isOpen) => listOfChanges.push([peerId, isOpen]),
    onUnsent: (peerId, list) => listOfUnsent.push(...list),
  });
  direct.configure({ enabled: true, ice_servers: iceServers });
  return { direct, link, listOfChanges, listOfUnsent };
}

const serverUrls = (configuration) => configuration.iceServers.flatMap((server) => [].concat(server.urls));
const hasTurnUrl = (configuration) => serverUrls(configuration).some((url) => /^turns?:/.test(url));
const offersTo = (link) => link.listOfSent.filter((message) => message.kind === "rtc_offer");
const statusReports = (link) => link.listOfSent.filter((message) => message.kind === "rtc_status").map((message) => message.body);
// An answer from a page of this version, or (features: null) from an older one.
const answerFor = (offer, features = LINK_FEATURES) =>
  signalEnvelope("answer", "guest", { attempt: offer.attempt, generation: offer.generation, type: "answer", sdp: "answer", ...(features ? { features } : {}) });
const olderAnswerFor = (offer) => signalEnvelope("answer", "guest", { attempt: offer.attempt, type: "answer", sdp: "answer" });
const hostOffer = (body) => signalEnvelope("offer", "host", { type: "offer", sdp: "o", policy: "all", features: LINK_FEATURES, ...body });
const sentOn = (channel) => channel.listOfSent.map((text) => JSON.parse(text));
const hasLostNote = (direct) => direct.log.some((line) => line.includes("lost:"));

// Runs `walk` once, under the hand clock and the recording RTCPeerConnection,
// and hands every example its record.
function scenario(walk, PeerConnectionClass = RecordingPeerConnection) {
  let promise = null;
  return () => (promise ||= (async () => {
    const realPeerConnection = globalThis.RTCPeerConnection;
    globalThis.RTCPeerConnection = PeerConnectionClass;
    clock.install();
    const seen = {};
    try {
      await walk(seen);
    } finally {
      clock.uninstall();
      globalThis.RTCPeerConnection = realPeerConnection;
    }
    return seen;
  })());
}

// ---------- the host's side ----------

const directInsideWindow = scenario(async (seen) => {
  const { direct, link, listOfChanges } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  seen.firstServers = { hasTurn: hasTurnUrl(pc.configuration), urls: serverUrls(pc.configuration) };
  seen.firstPolicy = pc.configuration.iceTransportPolicy;
  await pause(5);
  seen.offerFeatures = offersTo(link)[0].body.features;
  seen.wireKinds = [...new Set(link.listOfWireKinds)];
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(5);
  pc.openChannels(["host", "srflx"]);
  await pause(DIRECT_CONNECT_WINDOW_MS + 100);
  seen.neverAddsTurn = { configurations: pc.listOfConfigurations.length, restarts: pc.restartCount, offers: offersTo(link).length };
  seen.path = { path: direct.pathByPeer().guest?.path, lastChange: listOfChanges.at(-1) };
  direct.closeAll();
});

const turnByRestart = scenario(async (seen) => {
  const { direct, link, listOfChanges, listOfUnsent } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  seen.addsTurn = { configurations: pc.listOfConfigurations.length, hasTurn: hasTurnUrl(pc.configuration), policy: pc.configuration.iceTransportPolicy };
  seen.restartsSameConnection = { restarts: pc.restartCount, iceRestart: pc.listOfOfferOptions.at(-1).iceRestart, connections: RecordingPeerConnection.listOfConnections.length };
  const restart = offersTo(link).at(-1).body;
  seen.restartOffer = { restart: restart.restart, isSameAttempt: restart.attempt === offersTo(link)[0].body.attempt, generation: restart.generation };
  // A stale answer to the first offer changes nothing; the right one applies.
  direct.receiveSignal(answerFor({ ...restart, generation: 0 }));
  await pause(5);
  seen.staleAnswerState = pc.signalingState;
  direct.receiveSignal(answerFor(restart));
  await pause(5);
  seen.restartAnswerState = pc.signalingState;
  pc.openChannels(["relay", "srflx"]);
  await pause(5);
  seen.turnPath = direct.pathByPeer().guest?.path;

  // ---- the TURN link probes direct on the relink schedule ----
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  const probe = RecordingPeerConnection.listOfConnections[1];
  const probeOffer = offersTo(link).at(-1).body;
  seen.firstProbe = { isMade: Boolean(probe), hasTurn: probe ? hasTurnUrl(probe.configuration) : null, probe: probeOffer.probe, isNewAttempt: probeOffer.attempt !== restart.attempt };
  seen.turnStaysOpen = { isOpen: direct.isOpen("guest"), isClosed: pc.isClosed };
  direct.receiveSignal(answerFor(probeOffer));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  seen.probeGivesUp = { isClosed: probe.isClosed, isScreenTold: offersTo(link).some((offer) => offer.body.closed && offer.body.attempt === probeOffer.attempt) };
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  const secondProbe = RecordingPeerConnection.listOfConnections[2];
  const secondOffer = offersTo(link).at(-1).body;
  seen.secondProbe = { isMade: Boolean(secondProbe), probe: secondOffer.probe, isTurnOpen: direct.isOpen("guest") };
  direct.receiveSignal(answerFor(secondOffer));
  await pause(5);
  // An action the TURN link has sent but the screen has not confirmed, and
  // bytes still buffered on it.
  direct.send("guest", "game", { kind: "action", body: "take lumber" });
  pc.channel("game").bufferedAmount = 512;
  const changesBefore = listOfChanges.length;
  secondProbe.openChannels(["srflx", "srflx"]);
  await pause(5);
  seen.probeReplaces = { isProbeCurrent: direct.connections.get("guest").pc === secondProbe, path: direct.pathByPeer().guest?.path };
  const replayed = sentOn(secondProbe.channel("game"));
  seen.replay = { kind: replayed[0]?.kind, body: replayed[0]?.body, unsent: listOfUnsent.length };
  seen.keptWhileDraining = !pc.isClosed;
  pc.channel("game").bufferedAmount = 0;
  await pause(120);
  seen.closedAfterDrain = pc.isClosed;
  seen.changesAfterMove = listOfChanges.slice(changesBefore);
  seen.hasLostNote = hasLostNote(direct);
  direct.closeAll();
});

const neverDrains = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  pc.failIce();
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link).at(-1).body));
  await pause(5);
  pc.openChannels(["relay", "relay"]);
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  const probe = RecordingPeerConnection.listOfConnections[1];
  direct.receiveSignal(answerFor(offersTo(link).at(-1).body));
  await pause(5);
  pc.channel("game").bufferedAmount = 4096;
  probe.openChannels(["host", "host"]);
  await pause(RETIRE_DRAIN_MS - 150);
  seen.isOpenBeforeDrainLimit = !pc.isClosed;
  await pause(300);
  seen.isClosedAfterDrainLimit = pc.isClosed;
  direct.closeAll();
});

const probeCap = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  pc.failIce();
  await pause(5);
  seen.failureAddsTurn = { restarts: pc.restartCount, hasTurn: hasTurnUrl(pc.configuration) };
  direct.receiveSignal(answerFor(offersTo(link).at(-1).body));
  await pause(5);
  pc.openChannels(["relay", "relay"]);
  for (let round = 0; round < MAX_RECONNECTS_AFTER_LOSS + 1; round += 1) {
    await pause(RECONNECT_AFTER_LOSS_MS + 50);
    const last = offersTo(link).at(-1).body;
    if (last.probe) direct.receiveSignal(answerFor(last));
    await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  }
  seen.probes = { count: offersTo(link).filter((offer) => offer.body.probe).length, isTurnOpen: direct.isOpen("guest") };
  direct.closeAll();
});

const lostWhileProbing = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  let pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  pc.failIce();
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link).at(-1).body));
  await pause(5);
  pc.openChannels(["relay", "relay"]);
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  direct.reconnectsByPeer.set("guest", MAX_RECONNECTS_AFTER_LOSS - 1);
  pc.channel("game").remoteClose();
  const probeOffer = offersTo(link).at(-1).body;
  direct.receiveSignal(answerFor(probeOffer));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  const relinks = offersTo(link).filter((offer) => !offer.body.probe && !offer.body.closed && !offer.body.restart && offer.body.attempt > probeOffer.attempt);
  seen.relinkOnce = { relinks: relinks.length, count: direct.reconnectsByPeer.get("guest") };
  // That relink opens on TURN and is lost the same way, with the cap spent.
  pc = RecordingPeerConnection.listOfConnections.at(-1);
  direct.receiveSignal(answerFor(relinks[0].body));
  pc.failIce();
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link).at(-1).body));
  await pause(5);
  pc.openChannels(["relay", "relay"]);
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  const offersBefore = offersTo(link).length;
  direct.reconnectsByPeer.set("guest", MAX_RECONNECTS_AFTER_LOSS);
  pc.channel("game").remoteClose();
  const lastProbe = offersTo(link).at(-1).body;
  if (lastProbe.probe) direct.receiveSignal(answerFor(lastProbe));
  await pause(DIRECT_CONNECT_WINDOW_MS + RECONNECT_AFTER_LOSS_MS + 100);
  const later = offersTo(link).slice(offersBefore).filter((offer) => !offer.body.probe && !offer.body.closed);
  seen.capSpent = { relinks: later.length, hasConnection: direct.connections.has("guest") };
  direct.closeAll();
});

const windowFromAnswer = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(DIRECT_CONNECT_WINDOW_MS + 100);
  seen.beforeAnswer = { restarts: pc.restartCount, state: pc.signalingState };
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS - 300);
  seen.lateAnswer = { restarts: pc.restartCount, isClosed: pc.isClosed };
  await pause(400);
  seen.windowEnds = { restarts: pc.restartCount, hasTurn: hasTurnUrl(pc.configuration), restart: offersTo(link).at(-1).body.restart };
  direct.closeAll();
});

const setConfigurationThrows = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  const fresh = RecordingPeerConnection.listOfConnections[1];
  const freshOffer = offersTo(link).at(-1).body;
  seen.fresh = {
    isOldClosed: pc.isClosed, isMade: Boolean(fresh), hasTurn: fresh ? hasTurnUrl(fresh.configuration) : null,
    policy: fresh?.configuration.iceTransportPolicy, ice: freshOffer.ice, isRestart: Boolean(freshOffer.restart),
  };
  direct.closeAll();
}, NoRestartPeerConnection);

const noRestartIce = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  pc.restartIce = undefined;
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  const fresh = RecordingPeerConnection.listOfConnections[1];
  seen.fresh = { isOldClosed: pc.isClosed, isMade: Boolean(fresh), hasTurn: fresh ? hasTurnUrl(fresh.configuration) : null, ice: offersTo(link).at(-1).body.ice };
  direct.closeAll();
});

const restartFailed = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 50);
  const restart = offersTo(link).at(-1).body;
  direct.receiveSignal(signalEnvelope("answer", "guest", { attempt: restart.attempt, generation: restart.generation, restart_failed: true, features: LINK_FEATURES }));
  await pause(5);
  const fresh = RecordingPeerConnection.listOfConnections.at(-1);
  seen.fresh = { connections: RecordingPeerConnection.listOfConnections.length, hasTurn: hasTurnUrl(fresh.configuration), ice: offersTo(link).at(-1).body.ice };
  direct.closeAll();
});

const noTurnEntry = scenario(async (seen) => {
  const { direct, link, listOfChanges } = freshLinks([STUN]);
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(answerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 100);
  seen.notCut = { isClosed: pc.isClosed, restarts: pc.restartCount };
  await pause(CONNECT_TIMEOUT_MS - DIRECT_CONNECT_WINDOW_MS);
  seen.givesUp = { isClosed: pc.isClosed, lastChange: listOfChanges.at(-1), closed: offersTo(link).at(-1).body.closed };
  direct.closeAll();
});

const olderScreen = scenario(async (seen) => {
  const { direct, link } = freshLinks();
  direct.openTo("guest");
  const pc = RecordingPeerConnection.listOfConnections[0];
  await pause(5);
  direct.receiveSignal(olderAnswerFor(offersTo(link)[0].body));
  await pause(DIRECT_CONNECT_WINDOW_MS + 100);
  seen.noRestart = { restarts: pc.restartCount, offers: offersTo(link).length, isClosed: pc.isClosed };
  await pause(CONNECT_TIMEOUT_MS - DIRECT_CONNECT_WINDOW_MS);
  const retry = offersTo(link).at(-1).body;
  const retryPc = RecordingPeerConnection.listOfConnections.at(-1);
  seen.relayOnlyRetry = { isOldClosed: pc.isClosed, policy: retry.policy, configurationPolicy: retryPc.configuration.iceTransportPolicy, hasTurn: hasTurnUrl(retryPc.configuration) };
  direct.receiveSignal(olderAnswerFor(retry));
  await pause(5);
  retryPc.openChannels(["relay", "relay"]);
  await pause((RECONNECT_AFTER_LOSS_MS + DIRECT_CONNECT_WINDOW_MS) * 2);
  seen.noProbe = { hasProbe: offersTo(link).some((offer) => offer.body.probe), isOpen: direct.isOpen("guest") };
  // A relink after a loss starts with the TURN entries, as the older page expects.
  retryPc.channel("game").remoteClose();
  await pause(RECONNECT_AFTER_LOSS_MS + 50);
  const relinkPc = RecordingPeerConnection.listOfConnections.at(-1);
  seen.relink = { isNew: relinkPc !== retryPc, hasTurn: hasTurnUrl(relinkPc.configuration), policy: relinkPc.configuration.iceTransportPolicy };
  relinkPc.failIce();
  await pause(5);
  seen.relinkFailure = { restarts: relinkPc.restartCount, policy: offersTo(link).at(-1).body.policy };
  direct.closeAll();
});

// ---------- the screen's side ----------

const screenSide = scenario(async (seen) => {
  const { direct, link, listOfUnsent } = freshLinks();
  direct.expectedHostId = "host";
  const offer = (body) => direct.receiveSignal(hostOffer(body));
  offer({ attempt: 7, generation: 0 });
  await pause(5);
  const pc = RecordingPeerConnection.listOfConnections[0];
  const firstAnswer = link.listOfSent.at(-1);
  seen.answer = { kind: firstAnswer.kind, hasTurn: hasTurnUrl(pc.configuration), generation: firstAnswer.body.generation, features: firstAnswer.body.features };
  // ICE fails on the screen's side first: it keeps the connection for the restart.
  pc.failIce();
  await pause(5);
  seen.keepsForRestart = { isClosed: pc.isClosed, isCurrent: direct.connections.get("host")?.pc === pc, isWebsocketReported: statusReports(link).includes("websocket") };
  offer({ attempt: 7, generation: 1, restart: true });
  await pause(5);
  seen.restartAnswered = { hasTurn: hasTurnUrl(pc.configuration), connections: RecordingPeerConnection.listOfConnections.length, generation: link.listOfSent.at(-1).body.generation };
  await pause(CONNECT_TIMEOUT_MS + 100);
  seen.waitEnded = !pc.isClosed;
  pc.openChannels(["relay", "host"]);
  await pause(5);
  seen.reportedPath = direct.reportedPath;
  const openTime = link.listOfSent.filter((message) => message.kind === "rtc_open_time").at(-1);
  seen.openTime = openTime ? openTime.body : null;
  // ---- the swap, from the screen's side ----
  offer({ attempt: 9, generation: 0, probe: true });
  await pause(5);
  const probe = RecordingPeerConnection.listOfConnections[1];
  seen.probeBeside = { isOpen: direct.isOpen("host"), isTurnClosed: pc.isClosed, probeHasTurn: hasTurnUrl(probe.configuration) };
  direct.send("host", "game", { kind: "direct", body: "hello" });
  const listOfReports = statusReports(link);
  probe.openChannels(["host", "host"]);
  await pause(5);
  seen.waitsForHost = { isTurnCurrent: direct.connections.get("host").pc === pc, isTurnClosed: pc.isClosed, newReports: statusReports(link).length - listOfReports.length };
  pc.channel("game").remoteClose();
  await pause(5);
  seen.moved = { reports: statusReports(link).slice(listOfReports.length), isProbeCurrent: direct.connections.get("host").pc === probe, isTurnClosed: pc.isClosed };
  const replayed = sentOn(probe.channel("game"));
  seen.replay = { kind: replayed[0]?.kind, body: replayed[0]?.body, unsent: listOfUnsent.length };
  seen.hasLostNote = hasLostNote(direct);
  offer({ attempt: 3, policy: "relay", generation: undefined, features: undefined });
  await pause(5);
  const old = RecordingPeerConnection.listOfConnections.at(-1);
  seen.olderHostRelayOffer = { hasTurn: hasTurnUrl(old.configuration), policy: old.configuration.iceTransportPolicy };
  direct.closeAll();
});

const hostCloseLost = scenario(async (seen) => {
  const { direct, link, listOfUnsent } = freshLinks();
  direct.expectedHostId = "host";
  const offer = (body) => direct.receiveSignal(hostOffer(body));
  offer({ attempt: 7, generation: 0 });
  await pause(5);
  const pc = RecordingPeerConnection.listOfConnections[0];
  offer({ attempt: 7, generation: 1, restart: true });
  await pause(5);
  pc.openChannels(["relay", "host"]);
  await pause(5);
  offer({ attempt: 9, generation: 0, probe: true });
  await pause(5);
  const probe = RecordingPeerConnection.listOfConnections[1];
  direct.send("host", "game", { kind: "direct", body: "hello" });
  const listOfReports = statusReports(link);
  probe.openChannels(["host", "host"]);
  await pause(5);
  // The host moved and sent on the probe; its TURN-link close was lost.
  probe.channel("game").onmessage({ data: JSON.stringify({ kind: "world", body: "{}" }) });
  await pause(5);
  seen.moved = { reports: statusReports(link).slice(listOfReports.length), isProbeCurrent: direct.connections.get("host").pc === probe, isTurnClosed: pc.isClosed };
  const replayed = sentOn(probe.channel("game"));
  seen.replay = {
    isReplayed: replayed.some((message) => message.kind === "direct" && message.body === "hello"),
    unsent: listOfUnsent.length, hasLostNote: hasLostNote(direct),
  };
  direct.closeAll();
});

const noRestartComes = scenario(async (seen) => {
  const { direct } = freshLinks();
  direct.expectedHostId = "host";
  direct.receiveSignal(hostOffer({ attempt: 4, generation: 0 }));
  await pause(5);
  const pc = RecordingPeerConnection.listOfConnections[0];
  pc.failIce();
  await pause(CONNECT_TIMEOUT_MS - 300);
  seen.keptWhileWaiting = !pc.isClosed;
  await pause(400);
  seen.closedAtTimeout = { isClosed: pc.isClosed, hasConnection: direct.connections.has("host") };
  direct.closeAll();
});

const olderHost = scenario(async (seen) => {
  const { direct } = freshLinks();
  direct.expectedHostId = "host";
  direct.receiveSignal(signalEnvelope("offer", "host", { type: "offer", sdp: "o", policy: "all", attempt: 2 }));
  await pause(5);
  const pc = RecordingPeerConnection.listOfConnections[0];
  seen.turnFromStart = { hasTurn: hasTurnUrl(pc.configuration), policy: pc.configuration.iceTransportPolicy };
  pc.failIce();
  await pause(5);
  seen.closesAtOnce = pc.isClosed;
  direct.closeAll();
});

const oldSignalKinds = scenario(async (seen) => {
  const { direct } = freshLinks();
  direct.expectedHostId = "host";
  direct.receiveSignal({ kind: "rtc_offer", player_id: "host", body: JSON.stringify({ type: "offer", sdp: "o", policy: "all", features: LINK_FEATURES, attempt: 1, generation: 0 }) });
  await pause(5);
  seen.connections = RecordingPeerConnection.listOfConnections.length;
  direct.closeAll();
});

describe("direct_links ICE order (Woodshop ice_order_check)", () => {
  it("has a 1500 ms direct window inside the 4000 ms connect timeout", () => {
    expect([DIRECT_CONNECT_WINDOW_MS, CONNECT_TIMEOUT_MS]).toEqual([1500, 4000]);
  });

  describe("a direct pair opens inside the window", () => {
    it("a link starts with the STUN entries only", async () => {
      expect((await directInsideWindow()).firstServers).toEqual({ hasTurn: false, urls: STUN.urls });
    });
    it("the first try keeps the all transport policy", async () => {
      expect((await directInsideWindow()).firstPolicy).toBe("all");
    });
    it("the host's offer lists its link features", async () => {
      expect((await directInsideWindow()).offerFeatures).toEqual(["ice_restart", "probe"]);
    });
    it("(kit) every signaling step goes to the relay as one direct_link_signal kind", async () => {
      expect((await directInsideWindow()).wireKinds).toEqual([DIRECT_LINK_SIGNAL_KIND]);
    });
    it("a link that opens inside the window never adds TURN", async () => {
      expect((await directInsideWindow()).neverAddsTurn).toEqual({ configurations: 1, restarts: 0, offers: 1 });
    });
    it("it reports a direct path", async () => {
      expect((await directInsideWindow()).path).toEqual({ path: "direct", lastChange: ["guest", true] });
    });
  });

  describe("no direct pair inside the window: TURN joins by an ICE restart", () => {
    it("after the window the host adds the TURN entries with setConfiguration", async () => {
      expect((await turnByRestart()).addsTurn).toEqual({ configurations: 2, hasTurn: true, policy: "all" });
    });
    it("and restarts ICE on the same connection", async () => {
      expect((await turnByRestart()).restartsSameConnection).toEqual({ restarts: 1, iceRestart: true, connections: 1 });
    });
    it("the restart offer tells the screen to add TURN, same attempt, next generation", async () => {
      expect((await turnByRestart()).restartOffer).toEqual({ restart: true, isSameAttempt: true, generation: 1 });
    });
    it("an answer from before the restart is ignored", async () => {
      expect((await turnByRestart()).staleAnswerState).toBe("have-local-offer");
    });
    it("the restart's answer applies", async () => {
      expect((await turnByRestart()).restartAnswerState).toBe("stable");
    });
    it("a link that opened through TURN reports turn", async () => {
      expect((await turnByRestart()).turnPath).toBe("turn");
    });
    it(`a TURN link starts a STUN-only probe ${RECONNECT_AFTER_LOSS_MS} ms after it opens`, async () => {
      expect((await turnByRestart()).firstProbe).toEqual({ isMade: true, hasTurn: false, probe: true, isNewAttempt: true });
    });
    it("the TURN link stays open meanwhile", async () => {
      expect((await turnByRestart()).turnStaysOpen).toEqual({ isOpen: true, isClosed: false });
    });
    it("a probe with no direct pair gives up after the window and tells the screen", async () => {
      expect((await turnByRestart()).probeGivesUp).toEqual({ isClosed: true, isScreenTold: true });
    });
    it("the next probe follows on the same schedule", async () => {
      expect((await turnByRestart()).secondProbe).toEqual({ isMade: true, probe: true, isTurnOpen: true });
    });
    it("a probe that opens on a direct pair replaces the TURN link", async () => {
      expect((await turnByRestart()).probeReplaces).toEqual({ isProbeCurrent: true, path: "direct" });
    });
    it("the TURN link's unconfirmed action goes again on the new game channel, first", async () => {
      expect((await turnByRestart()).replay).toEqual({ kind: "action", body: "take lumber", unsent: 0 });
    });
    it("the host keeps the TURN link open while its buffer drains", async () => {
      expect((await turnByRestart()).keptWhileDraining).toBe(true);
    });
    it("then the host closes the TURN link", async () => {
      expect((await turnByRestart()).closedAfterDrain).toBe(true);
    });
    it("the game saw one more open link and no close", async () => {
      expect((await turnByRestart()).changesAfterMove).toEqual([["guest", true]]);
    });
    it("the old TURN link closed without a lost note", async () => {
      expect((await turnByRestart()).hasLostNote).toBe(false);
    });
  });

  describe("a TURN link whose buffer never drains", () => {
    it(`still closes ${RETIRE_DRAIN_MS} ms after the move`, async () => {
      const seen = await neverDrains();
      expect([seen.isOpenBeforeDrainLimit, seen.isClosedAfterDrainLimit]).toEqual([true, true]);
    });
  });

  describe("probes stop after MAX_RECONNECTS_AFTER_LOSS per screen", () => {
    it("ICE failing inside the window adds TURN at once", async () => {
      expect((await probeCap()).failureAddsTurn).toEqual({ restarts: 1, hasTurn: true });
    });
    it(`a TURN link that never finds direct stops after ${MAX_RECONNECTS_AFTER_LOSS} probes and stays up`, async () => {
      expect((await probeCap()).probes).toEqual({ count: MAX_RECONNECTS_AFTER_LOSS, isTurnOpen: true });
    });
  });

  describe("a TURN link lost while its probe tries", () => {
    it("a probe that fails after its TURN link went relinks once, counted against the cap", async () => {
      expect((await lostWhileProbing()).relinkOnce).toEqual({ relinks: 1, count: MAX_RECONNECTS_AFTER_LOSS });
    });
    it("with the cap spent, the screen stays on the relay WebSocket", async () => {
      expect((await lostWhileProbing()).capSpent).toEqual({ relinks: 0, hasConnection: false });
    });
  });

  describe("the window starts when the answer applies", () => {
    it("with the answer still on its way the host does not restart", async () => {
      expect((await windowFromAnswer()).beforeAnswer).toEqual({ restarts: 0, state: "have-local-offer" });
    });
    it("a late answer still gets the whole direct window", async () => {
      expect((await windowFromAnswer()).lateAnswer).toEqual({ restarts: 0, isClosed: false });
    });
    it("and TURN joins when that window ends", async () => {
      expect((await windowFromAnswer()).windowEnds).toEqual({ restarts: 1, hasTurn: true, restart: true });
    });
  });

  describe("a browser that cannot restart ICE", () => {
    it("when setConfiguration throws the host opens a fresh connection with the TURN entries", async () => {
      expect((await setConfigurationThrows()).fresh).toEqual({ isOldClosed: true, isMade: true, hasTurn: true, policy: "all", ice: "full", isRestart: false });
    });
    it("with no restartIce the host opens a fresh connection with the TURN entries", async () => {
      expect((await noRestartIce()).fresh).toEqual({ isOldClosed: true, isMade: true, hasTurn: true, ice: "full" });
    });
    it("a screen that could not add TURN gets a fresh connection with the TURN entries", async () => {
      expect((await restartFailed()).fresh).toEqual({ connections: 2, hasTurn: true, ice: "full" });
    });
  });

  describe("a welcome with no TURN entry", () => {
    it("the first try is not cut at the direct window", async () => {
      expect((await noTurnEntry()).notCut).toEqual({ isClosed: false, restarts: 0 });
    });
    it("it gives up at the connect timeout and the screen stays on the WebSocket", async () => {
      expect((await noTurnEntry()).givesUp).toEqual({ isClosed: true, lastChange: ["guest", false], closed: true });
    });
  });

  describe("the host with a screen whose page is older", () => {
    it("an older screen's link gets no ICE restart after the window", async () => {
      expect((await olderScreen()).noRestart).toEqual({ restarts: 0, offers: 1, isClosed: false });
    });
    it("at the connect timeout it gets the older relay-only retry with the TURN entries", async () => {
      expect((await olderScreen()).relayOnlyRetry).toEqual({ isOldClosed: true, policy: "relay", configurationPolicy: "relay", hasTurn: true });
    });
    it("an older screen's TURN link never gets a probe", async () => {
      expect((await olderScreen()).noProbe).toEqual({ hasProbe: false, isOpen: true });
    });
    it("an older screen's relink has the TURN entries from the start", async () => {
      expect((await olderScreen()).relink).toEqual({ isNew: true, hasTurn: true, policy: "all" });
    });
    it("and an ICE failure on it goes straight to the relay-only retry, never a restart", async () => {
      expect((await olderScreen()).relinkFailure).toEqual({ restarts: 0, policy: "relay" });
    });
  });

  describe("the screen's side", () => {
    it("a screen answers with the STUN entries only, listing its link features", async () => {
      expect((await screenSide()).answer).toEqual({ kind: "rtc_answer", hasTurn: false, generation: 0, features: [...LINK_FEATURES] });
    });
    it("when ICE fails on the screen's side it keeps the connection for the host's restart", async () => {
      expect((await screenSide()).keepsForRestart).toEqual({ isClosed: false, isCurrent: true, isWebsocketReported: false });
    });
    it("a restart offer adds TURN on the screen's side and is answered on the same connection", async () => {
      expect((await screenSide()).restartAnswered).toEqual({ hasTurn: true, connections: 1, generation: 1 });
    });
    it("once the restart came, the wait for it ends", async () => {
      expect((await screenSide()).waitEnded).toBe(true);
    });
    it("the screen reports turn to the relay", async () => {
      expect((await screenSide()).reportedPath).toBe("turn");
    });
    it("and how long the link took to open, for relay health", async () => {
      const openTime = (await screenSide()).openTime;
      expect(openTime.path).toBe("turn");
      expect(Number.isInteger(openTime.ms)).toBe(true);
      expect(openTime.ms >= CONNECT_TIMEOUT_MS).toBe(true);
    });
    it("a probe offer opens beside the TURN link", async () => {
      expect((await screenSide()).probeBeside).toEqual({ isOpen: true, isTurnClosed: false, probeHasTurn: false });
    });
    it("when the probe opens the screen waits for the host to move", async () => {
      expect((await screenSide()).waitsForHost).toEqual({ isTurnCurrent: true, isTurnClosed: false, newReports: 0 });
    });
    it("when the host closes the TURN link the screen moves to the probe and reports direct, with no WebSocket report between", async () => {
      expect((await screenSide()).moved).toEqual({ reports: ["direct"], isProbeCurrent: true, isTurnClosed: true });
    });
    it("the screen's unconfirmed message goes again on the new game channel", async () => {
      expect((await screenSide()).replay).toEqual({ kind: "direct", body: "hello", unsent: 0 });
    });
    it("the screen's move closed no link on the way", async () => {
      expect((await screenSide()).hasLostNote).toBe(false);
    });
    it("an older host's relay-only offer still gets the TURN entries", async () => {
      expect((await screenSide()).olderHostRelayOffer).toEqual({ hasTurn: true, policy: "relay" });
    });
  });

  describe("the swap, when the host's close of the TURN link never arrives", () => {
    it("the host's first message on the probe moves the screen there and reports direct", async () => {
      expect((await hostCloseLost()).moved).toEqual({ reports: ["direct"], isProbeCurrent: true, isTurnClosed: true });
    });
    it("and the screen's unconfirmed message goes again on the new game channel, with no link lost", async () => {
      expect((await hostCloseLost()).replay).toEqual({ isReplayed: true, unsent: 0, hasLostNote: false });
    });
  });

  describe("the screen's side when no restart comes", () => {
    it("a screen whose host sends no restart closes its side at the connect timeout", async () => {
      const seen = await noRestartComes();
      expect(seen.keptWhileWaiting).toBe(true);
      expect(seen.closedAtTimeout).toEqual({ isClosed: true, hasConnection: false });
    });
  });

  describe("the screen's side with an older host", () => {
    it("an older host's offer (no features) gets the TURN entries from the start", async () => {
      expect((await olderHost()).turnFromStart).toEqual({ hasTurn: true, policy: "all" });
    });
    it("and an ICE failure there closes the screen's side at once, as before", async () => {
      expect((await olderHost()).closesAtOnce).toBe(true);
    });
  });

  describe("(kit) the relay's signal kind", () => {
    it("ignores Woodshop's separate rtc_offer kind: the kit relay carries only direct_link_signal", async () => {
      expect((await oldSignalKinds()).connections).toBe(0);
    });
  });
});

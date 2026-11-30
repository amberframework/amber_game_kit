// Lifted from Woodshop/Quest web/js/direct_links.js (byte-identical in both, 2026-11-30).
// Changed for the kit relay: one `direct_link_signal` kind replaces rtc_offer,
// rtc_answer and rtc_candidate (receiveSignal / signal); everything else is as lifted.

// Direct links between the host phone and each guest or TV, over WebRTC data
// channels. The relay only introduces the two ends: offers, answers and ICE
// candidates travel as `direct_link_signal` envelopes (signal offer, answer
// or candidate) over the relay WebSocket. After that, positions, worlds, actions
// and replies go straight between the two screens.
//
// The host opens one RTCPeerConnection to each guest and TV, with two
// channels: "positions" (unordered, never resent: a newer position replaces a
// lost one) and "game" (ordered and reliable).
//
// TURN comes last. Both ends start with the STUN entries only, so ICE can
// pick nothing but a direct pair (host, server-reflexive or peer-reflexive
// candidates). If the link has not opened DIRECT_CONNECT_WINDOW_MS after the
// answer applied, or ICE fails, the host adds the TURN entries on both ends
// (setConfiguration) and restarts ICE on the same connection; it then has
// CONNECT_TIMEOUT_MS to open. A browser that cannot restart that way gets a
// fresh connection with the TURN entries instead. If that fails too, or a
// screen declines, the screen stays on the relay WebSocket. With no TURN
// entry in the welcome, the first try gets CONNECT_TIMEOUT_MS.
//
// A link that opened through TURN tries direct again on the relink schedule
// (RECONNECT_AFTER_LOSS_MS apart, at most MAX_RECONNECTS_AFTER_LOSS times per
// screen): a second, STUN-only connection (a "probe") opens beside the TURN
// link. When its channels open on a direct pair, the host moves to it, sends
// again whatever the TURN link had not confirmed, and closes the TURN link
// once its buffers drain; the screen moves when that close arrives, or on
// the host's first message over the probe, whichever comes first.
//
// Pages from before TURN came last know nothing of restarts or probes. Each
// side lists LINK_FEATURES in its offer or answer, and a side that lists none
// gets the older behavior: TURN entries from the start, a relay-only retry
// when that times out, and no probes.
//
// The page chooses with `?p2p=on|off|auto`; auto follows the relay's
// `webrtc.enabled` setting from the welcome.

// A direct pair opened 65-341 ms after the offer (median 77 ms, 249 links) in
// the playtests up to 2026-11-28; 1500 ms after the answer leaves room for
// STUN round trips on a slow mobile network before TURN is added. The relay's
// health line shows real time-to-open per path (`rtc_open_time`).
export const DIRECT_CONNECT_WINDOW_MS = 1500;
export const CONNECT_TIMEOUT_MS = 4000;
export const RECONNECT_AFTER_LOSS_MS = 1000;
export const MAX_RECONNECTS_AFTER_LOSS = 3;
// How long the host waits for a retired TURN link's buffers to drain.
export const RETIRE_DRAIN_MS = 500;
// What this page's links can do beyond an older page's.
export const LINK_FEATURES = Object.freeze(["ice_restart", "probe"]);
const CANDIDATE_BATCH_MS = 60;
const DRAIN_CHECK_MS = 50;
// Game-channel messages that must arrive: each is confirmed by an "ack", and
// any still unconfirmed when the link closes go to onUnsent, so the game can
// send them again over the relay WebSocket.
const CONFIRMED_KINDS = new Set(["action", "direct"]);

// The relay message kind for every signaling step (gk2/relay DirectLinkSignal).
export const DIRECT_LINK_SIGNAL_KIND = "direct_link_signal";
const SIGNAL_BY_OLD_KIND = Object.freeze({ rtc_offer: "offer", rtc_answer: "answer", rtc_candidate: "candidate" });

export function p2pModeFromQuery(search = location.search) {
  const value = new URLSearchParams(search).get("p2p");
  return value === "on" || value === "off" ? value : "auto";
}

function isTurnUrl(url) {
  return /^turns?:/.test(String(url));
}

function listOfFeatures(body) {
  return Array.isArray(body.features) ? body.features.filter((feature) => typeof feature === "string") : null;
}

export class DirectLinks {
  // onMessage(fromId, message) gets every message a channel delivers;
  // onChange(peerId, isOpen) fires when a link opens or closes.
  constructor({ link, mode, onMessage, onChange, onUnsent }) {
    this.link = link;
    this.mode = mode;
    this.onMessage = onMessage;
    this.onChange = onChange || (() => {});
    this.onUnsent = onUnsent || (() => {});
    // A guest or TV takes offers only from the host the relay named.
    this.expectedHostId = null;
    this.messageCounter = 0;
    this.iceServers = [];
    this.isEnabledByRelay = false;
    this.connections = new Map();
    // A direct probe beside a TURN link, at most one per peer.
    this.probesByPeer = new Map();
    // A TURN link a probe replaced, draining before the host closes it.
    this.retiringByPeer = new Map();
    this.wantedPeers = new Set();
    this.reconnectsByPeer = new Map();
    this.probeCountByPeer = new Map();
    // Screens whose last answer listed no LINK_FEATURES (an older page).
    this.olderPeers = new Set();
    this.attemptCounter = 0;
    this.reportedPath = "websocket";
    this.receivedCountByKind = {};
    this.sentCountByKind = {};
    this.log = [];
  }

  // The `webrtc` part of a welcome: { enabled, ice_servers }.
  configure(webrtc) {
    if (!webrtc) return;
    this.iceServers = Array.isArray(webrtc.ice_servers) ? webrtc.ice_servers : [];
    this.isEnabledByRelay = Boolean(webrtc.enabled);
  }

  isWanted() {
    if (typeof RTCPeerConnection === "undefined") return false;
    return this.mode === "on" || (this.mode === "auto" && this.isEnabledByRelay);
  }

  hasTurn() {
    return this.iceServers.some((server) => [].concat(server.urls || []).some(isTurnUrl));
  }

  // The welcome's entries with every TURN URL taken out: what a link starts with.
  stunOnlyIceServers() {
    const list = [];
    for (const server of this.iceServers) {
      const urls = [].concat(server.urls || []).filter((url) => !isTurnUrl(url));
      if (urls.length) list.push({ urls });
    }
    return list;
  }

  isOpen(peerId) {
    const connection = this.connections.get(peerId);
    return Boolean(connection && connection.isOpen);
  }

  listOfOpenPeerIds() {
    return [...this.connections.values()].filter((connection) => connection.isOpen).map((connection) => connection.peerId);
  }

  // A guest or TV has at most one link: the one to its host.
  hostPeerId() {
    const open = [...this.connections.values()].find((connection) => connection.isOpen && !connection.isOfferer);
    return open ? open.peerId : null;
  }

  // How each open link runs: "direct" or "turn", and the candidate types.
  pathByPeer() {
    const result = {};
    for (const connection of this.connections.values()) {
      if (connection.isOpen) result[connection.peerId] = { path: connection.path, candidateTypes: connection.candidateTypes };
    }
    return result;
  }

  supports(connection, feature) {
    return Boolean(connection.peerFeatures && connection.peerFeatures.includes(feature));
  }

  send(peerId, channelName, message) {
    const connection = this.connections.get(peerId);
    if (!connection || !connection.isOpen) return false;
    const channel = connection.channels[channelName];
    if (!channel || channel.readyState !== "open") return false;
    const isConfirmed = channelName === "game" && CONFIRMED_KINDS.has(message.kind);
    const outgoing = isConfirmed ? { ...message, seq: ++this.messageCounter } : message;
    try {
      channel.send(JSON.stringify(outgoing));
    } catch {
      return false;
    }
    if (isConfirmed) connection.unconfirmedBySeq.set(outgoing.seq, message);
    this.sentCountByKind[message.kind] = (this.sentCountByKind[message.kind] || 0) + 1;
    return true;
  }

  // ---------- the host's side: it offers ----------

  // A fresh link. A screen with this page's features starts STUN only, and
  // TURN joins later if no direct pair opens; an older page's screen gets the
  // TURN entries from the start ("full") and a relay-only retry ("relay").
  openTo(peerId, stage = null) {
    if (!this.isWanted()) return;
    this.wantedPeers.add(peerId);
    this.close(peerId);
    const chosen = stage || (this.olderPeers.has(peerId) ? "full" : "direct");
    const connection = this.makeConnection(peerId, chosen, true, ++this.attemptCounter);
    this.offerChannels(connection);
    // The direct window starts when the answer applies (receiveAnswer); until
    // then the connect timeout covers a screen that never answers.
    connection.timer = setTimeout(() => this.gaveUpOn(connection, connection.hasRemoteDescription ? "timed out" : "no answer"), CONNECT_TIMEOUT_MS);
    const label = { direct: "all, STUN only", full: "all, TURN entries: older page", relay: "relay: older page", turn: "all, TURN entries: fresh connection" }[chosen];
    this.note(peerId, `offer (${label})`);
    this.sendOffer(connection, chosen === "turn" ? { ice: "full" } : {});
  }

  offerChannels(connection) {
    const pc = connection.pc;
    this.attachChannel(connection, pc.createDataChannel("positions", { ordered: false, maxRetransmits: 0 }));
    this.attachChannel(connection, pc.createDataChannel("game", { ordered: true }));
  }

  // Makes and signals an offer; `extra` rides in the body (restart, probe).
  sendOffer(connection, extra, options = undefined) {
    const pc = connection.pc;
    const generation = connection.generation;
    if (!connection.offeredAt) connection.offeredAt = performance.now();
    pc.createOffer(options)
      .then((offer) => pc.setLocalDescription(offer))
      .then(() => {
        if (!this.isLive(connection) || connection.generation !== generation) return;
        this.signal("rtc_offer", connection.peerId, {
          attempt: connection.attempt, generation, policy: connection.stage === "relay" ? "relay" : "all", type: "offer", sdp: pc.localDescription.sdp,
          features: LINK_FEATURES, ...extra,
        });
      })
      .catch((error) => this.failed(connection, `offer failed: ${error.message}`));
  }

  // The host's direct try did not open: add the TURN entries on both ends and
  // restart ICE on the same connection, or open a fresh connection with them
  // when this browser cannot restart that way.
  addTurn(connection, reason) {
    if (!this.isCurrent(connection) || connection.isOpen || connection.stage !== "direct") return;
    const pc = connection.pc;
    clearTimeout(connection.timer);
    if (pc.signalingState !== "stable") {
      // An answer is still on its way; the connect timeout stands.
      connection.timer = setTimeout(() => this.gaveUpOn(connection, "no answer"), CONNECT_TIMEOUT_MS);
      return;
    }
    if (/^(connected|completed)$/.test(pc.iceConnectionState)) {
      // ICE already has a direct pair; the channels are on their way.
      connection.timer = setTimeout(() => this.gaveUpOn(connection, "timed out"), CONNECT_TIMEOUT_MS);
      return;
    }
    if (!this.supports(connection, "ice_restart")) {
      // An older page cannot restart; it gets its relay-only retry instead.
      this.gaveUpOn(connection, reason);
      return;
    }
    let why = null;
    if (typeof pc.setConfiguration !== "function" || typeof pc.restartIce !== "function") {
      why = "this browser has no setConfiguration or restartIce";
    } else {
      try {
        pc.setConfiguration({ iceServers: this.iceServers, iceTransportPolicy: "all" });
        pc.restartIce();
      } catch (error) {
        why = `the TURN entries did not apply: ${error.message}`;
      }
    }
    if (why) {
      this.freshTurnLink(connection, `${reason}; ${why}`);
      return;
    }
    connection.stage = "turn";
    connection.generation += 1;
    connection.hasRemoteDescription = false;
    connection.timer = setTimeout(() => this.gaveUpOn(connection, "timed out"), CONNECT_TIMEOUT_MS);
    this.note(connection.peerId, `adding TURN (${reason}), ICE restart`);
    this.sendOffer(connection, { restart: true }, { iceRestart: true });
  }

  // TURN by a new connection rather than an ICE restart.
  freshTurnLink(connection, reason) {
    const peerId = connection.peerId;
    this.note(peerId, `adding TURN (${reason}), fresh connection`);
    this.close(peerId);
    this.openTo(peerId, "turn");
  }

  // A TURN link gets a direct probe RECONNECT_AFTER_LOSS_MS from now, up to
  // MAX_RECONNECTS_AFTER_LOSS times per screen, and only when the screen's
  // page knows probes.
  scheduleDirectProbe(connection) {
    if (!connection.isOfferer || connection.path !== "turn" || !this.supports(connection, "probe")) return;
    const peerId = connection.peerId;
    const count = this.probeCountByPeer.get(peerId) || 0;
    if (count >= MAX_RECONNECTS_AFTER_LOSS) return;
    this.probeCountByPeer.set(peerId, count + 1);
    clearTimeout(connection.probeTimer);
    connection.probeTimer = setTimeout(() => {
      if (this.isCurrent(connection) && connection.isOpen && this.wantedPeers.has(peerId)) this.probeDirect(connection);
    }, RECONNECT_AFTER_LOSS_MS);
  }

  probeDirect(turnLink) {
    const peerId = turnLink.peerId;
    this.closeProbe(peerId);
    const probe = this.makeConnection(peerId, "direct", true, ++this.attemptCounter, true);
    this.offerChannels(probe);
    // As with a first try, the window starts when the answer applies.
    probe.timer = setTimeout(() => this.probeFailed(probe, "no answer"), CONNECT_TIMEOUT_MS);
    this.note(peerId, `probe direct (${this.probeCountByPeer.get(peerId)}/${MAX_RECONNECTS_AFTER_LOSS})`);
    this.sendOffer(probe, { probe: true });
  }

  probeFailed(probe, reason) {
    if (this.probesByPeer.get(probe.peerId) !== probe) return;
    const peerId = probe.peerId;
    this.closeProbe(peerId);
    this.note(peerId, `probe gave up: ${reason}`);
    if (!probe.isOfferer) {
      // The screen's TURN link closed while its probe was still opening.
      if (probe.isTakingOver && !this.connections.has(peerId)) this.lostLink(probe, reason);
      return;
    }
    if (reason !== "declined") this.signal("rtc_offer", peerId, { attempt: probe.attempt, closed: true });
    const turnLink = this.connections.get(peerId);
    if (turnLink && turnLink.isOpen) {
      this.scheduleDirectProbe(turnLink);
      return;
    }
    if (turnLink || !this.wantedPeers.has(peerId)) return;
    // The TURN link went while the probe tried: a relink, which counts
    // against the same cap as any relink after a loss.
    const count = this.reconnectsByPeer.get(peerId) || 0;
    if (count >= MAX_RECONNECTS_AFTER_LOSS) {
      this.note(peerId, "no relinks left; the screen stays on the relay WebSocket");
      return;
    }
    this.reconnectsByPeer.set(peerId, count + 1);
    this.openTo(peerId);
  }

  // The host's probe opened on a direct pair: it takes the TURN link's place.
  // What the TURN link had not confirmed is sent again on the new game
  // channel before anything newer, and the TURN link closes (host side only)
  // once its buffers drain. The game sees one more open link, not a close.
  promoteProbe(probe) {
    const peerId = probe.peerId;
    this.probesByPeer.delete(peerId);
    probe.isProbe = false;
    probe.isOpen = true;
    const old = this.connections.get(peerId);
    this.connections.set(peerId, probe);
    if (old) this.retire(old);
  }

  retire(old) {
    const peerId = old.peerId;
    old.isOpen = false;
    clearTimeout(old.timer);
    clearTimeout(old.probeTimer);
    this.replayUnconfirmed(old);
    for (const channel of Object.values(old.channels)) channel.onclose = null;
    this.closeRetiring(peerId);
    this.retiringByPeer.set(peerId, old);
    const startedAt = performance.now();
    const drain = () => {
      if (this.retiringByPeer.get(peerId) !== old) return;
      const isDrained = Object.values(old.channels).every((channel) => channel.readyState !== "open" || !channel.bufferedAmount);
      if (isDrained || performance.now() - startedAt >= RETIRE_DRAIN_MS) {
        this.closeRetiring(peerId);
        return;
      }
      old.timer = setTimeout(drain, DRAIN_CHECK_MS);
    };
    old.timer = setTimeout(drain, DRAIN_CHECK_MS);
  }

  closeRetiring(peerId) {
    const old = this.retiringByPeer.get(peerId);
    if (!old) return;
    this.retiringByPeer.delete(peerId);
    this.shutDown(old);
  }

  // Sends a replaced link's unconfirmed messages again, oldest first, on the
  // link that replaced it.
  replayUnconfirmed(old) {
    const listOfEntries = [...old.unconfirmedBySeq.entries()].sort((a, b) => a[0] - b[0]);
    old.unconfirmedBySeq.clear();
    const listOfUnsent = listOfEntries.map(([, message]) => message).filter((message) => !this.send(old.peerId, "game", message));
    if (listOfUnsent.length) this.onUnsent(old.peerId, listOfUnsent);
  }

  // The screen left: no more links to it.
  forget(peerId) {
    this.wantedPeers.delete(peerId);
    this.reconnectsByPeer.delete(peerId);
    this.probeCountByPeer.delete(peerId);
    this.olderPeers.delete(peerId);
    this.close(peerId);
  }

  // ---------- incoming signals ----------

  receiveSignal(envelope) {
    let body;
    try { body = JSON.parse(envelope.body); } catch { return; }
    if (!body || typeof body !== "object") return;
    const fromId = envelope.player_id;
    // The kit relay carries every step as one `direct_link_signal` kind:
    // body {signal: "offer" | "answer" | "candidate", data: <this page's JSON>}.
    if (envelope.kind !== DIRECT_LINK_SIGNAL_KIND) return;
    const signal = body.signal;
    try { body = JSON.parse(body.data); } catch { return; }
    if (!body || typeof body !== "object") return;
    if (signal === "offer") this.receiveOffer(fromId, body);
    else if (signal === "answer") this.receiveAnswer(fromId, body);
    else if (signal === "candidate") this.receiveCandidates(fromId, body);
  }

  receiveOffer(fromId, offer) {
    if (!this.expectedHostId || fromId !== this.expectedHostId) {
      this.note(fromId, "ignored an offer from a screen that is not the host");
      return;
    }
    if (offer.closed) {
      // The host gave up on this attempt; stop waiting for ICE to fail.
      const connection = this.connections.get(fromId);
      if (connection && connection.attempt === offer.attempt) this.close(fromId);
      const probe = this.probesByPeer.get(fromId);
      if (probe && probe.attempt === offer.attempt) this.closeProbe(fromId);
      return;
    }
    if (offer.restart) {
      // The host is adding TURN to the link it is still opening.
      const connection = this.connections.get(fromId);
      if (!connection || connection.isOfferer || connection.attempt !== offer.attempt) return;
      clearTimeout(connection.timer);
      connection.stage = "turn";
      connection.generation = offer.generation || 0;
      connection.hasRemoteDescription = false;
      try {
        if (typeof connection.pc.setConfiguration !== "function") throw new Error("this browser has no setConfiguration");
        connection.pc.setConfiguration({ iceServers: this.iceServers, iceTransportPolicy: "all" });
      } catch (error) {
        // The host opens a fresh connection with the TURN entries instead.
        this.note(fromId, `TURN entries did not apply (${error.message}); asking for a fresh connection`);
        this.signal("rtc_answer", fromId, { attempt: offer.attempt, generation: connection.generation, restart_failed: true, features: LINK_FEATURES });
        return;
      }
      this.note(fromId, "adding TURN, ICE restart");
      this.answer(connection, offer);
      return;
    }
    if (!this.isWanted()) {
      this.signal("rtc_answer", fromId, { attempt: offer.attempt, declined: true });
      return;
    }
    const isProbe = Boolean(offer.probe);
    // A probe opens beside the TURN link, which stays up meanwhile.
    if (isProbe) this.closeProbe(fromId);
    else this.closeAll();
    // Policy "relay" is an older host's relay-only retry; an older host (no
    // features) or a fresh TURN connection gets the TURN entries at once.
    const hostFeatures = listOfFeatures(offer);
    let stage = "direct";
    if (offer.policy === "relay") stage = "relay";
    else if (!hostFeatures || offer.ice === "full") stage = "full";
    const connection = this.makeConnection(fromId, stage, false, offer.attempt, isProbe);
    connection.generation = offer.generation || 0;
    connection.peerFeatures = hostFeatures || [];
    connection.offeredAt = performance.now();
    connection.pc.ondatachannel = (event) => this.attachChannel(connection, event.channel);
    const label = { direct: "all, STUN only", full: hostFeatures ? "all, TURN entries" : "all, TURN entries: older host", relay: "relay" }[stage];
    this.note(fromId, isProbe ? "answer (direct probe)" : `answer (${label})`);
    this.answer(connection, offer);
  }

  // Answers a connection's offers one at a time, so a restart offer never
  // lands while the first answer is still being made.
  answer(connection, offer) {
    const pc = connection.pc;
    const generation = connection.generation;
    connection.signalSteps = connection.signalSteps
      .then(() => pc.setRemoteDescription({ type: "offer", sdp: offer.sdp }))
      .then(() => this.remoteDescriptionSet(connection))
      .then(() => pc.createAnswer())
      .then((answer) => pc.setLocalDescription(answer))
      .then(() => {
        if (!this.isLive(connection) || connection.generation !== generation) return;
        this.signal("rtc_answer", connection.peerId, {
          attempt: connection.attempt, generation, type: "answer", sdp: pc.localDescription.sdp, features: LINK_FEATURES,
        });
      })
      .catch((error) => {
        this.note(connection.peerId, `answer failed: ${error.message}`);
        if (connection.isProbe) this.closeProbe(connection.peerId);
        else if (this.isCurrent(connection)) this.close(connection.peerId);
      });
  }

  receiveAnswer(fromId, answer) {
    const connection = this.connectionFor(fromId, answer.attempt);
    if (!connection || !connection.isOfferer) return;
    if (answer.declined) {
      if (connection.isProbe) {
        this.probeFailed(connection, "declined");
        return;
      }
      this.wantedPeers.delete(fromId);
      this.gaveUpOn(connection, "declined");
      return;
    }
    if (answer.restart_failed) {
      if (this.isCurrent(connection) && !connection.isOpen && connection.generation === answer.generation) {
        this.freshTurnLink(connection, "the screen could not add the TURN entries");
      }
      return;
    }
    // An answer to the offer from before an ICE restart is stale.
    if ((answer.generation || 0) !== connection.generation || connection.pc.signalingState !== "have-local-offer") return;
    const features = listOfFeatures(answer);
    connection.peerFeatures = features || [];
    if (!connection.isProbe) {
      if (features) this.olderPeers.delete(fromId);
      else if (!this.olderPeers.has(fromId)) {
        this.olderPeers.add(fromId);
        this.note(fromId, "the screen's page is older: no ICE restart and no probes for it");
      }
    }
    connection.pc.setRemoteDescription({ type: "answer", sdp: answer.sdp })
      .then(() => {
        this.remoteDescriptionSet(connection);
        this.answerApplied(connection);
      })
      .catch((error) => this.failed(connection, `answer did not apply: ${error.message}`));
  }

  // The direct window starts here, not at the offer, so relay round trips
  // and a slow answer do not eat into it.
  answerApplied(connection) {
    if (!this.isLive(connection) || connection.isOpen || connection.isOpening) return;
    connection.answeredAt = performance.now();
    if (connection.stage !== "direct") return;
    if (connection.isProbe) {
      clearTimeout(connection.timer);
      connection.timer = setTimeout(() => this.probeFailed(connection, `no direct path in ${DIRECT_CONNECT_WINDOW_MS} ms`), DIRECT_CONNECT_WINDOW_MS);
      return;
    }
    if (!this.hasTurn() || !this.supports(connection, "ice_restart")) return;
    clearTimeout(connection.timer);
    connection.timer = setTimeout(() => this.addTurn(connection, `no direct path ${DIRECT_CONNECT_WINDOW_MS} ms after the answer`), DIRECT_CONNECT_WINDOW_MS);
  }

  // The link, or the probe beside it, that a signal's attempt number names.
  connectionFor(peerId, attempt) {
    const connection = this.connections.get(peerId);
    if (connection && connection.attempt === attempt) return connection;
    const probe = this.probesByPeer.get(peerId);
    if (probe && probe.attempt === attempt) return probe;
    return null;
  }

  receiveCandidates(fromId, message) {
    const connection = this.connectionFor(fromId, message.attempt);
    if (!connection || !Array.isArray(message.candidates)) return;
    if (!connection.hasRemoteDescription) {
      connection.listOfPendingCandidates.push(...message.candidates);
      return;
    }
    for (const candidate of message.candidates) connection.pc.addIceCandidate(candidate).catch(() => {});
  }

  // ---------- both sides ----------

  close(peerId) {
    this.closeProbe(peerId);
    this.closeRetiring(peerId);
    const connection = this.connections.get(peerId);
    if (!connection) return;
    this.connections.delete(peerId);
    this.shutDown(connection);
  }

  closeProbe(peerId) {
    const probe = this.probesByPeer.get(peerId);
    if (!probe) return;
    this.probesByPeer.delete(peerId);
    this.shutDown(probe);
  }

  // Every link, and every wish to relink: the screen's role is changing.
  closeAll() {
    this.wantedPeers.clear();
    this.reconnectsByPeer.clear();
    this.probeCountByPeer.clear();
    const listOfPeerIds = new Set([...this.connections.keys(), ...this.probesByPeer.keys(), ...this.retiringByPeer.keys()]);
    for (const peerId of listOfPeerIds) this.close(peerId);
  }

  // stage: "direct" (STUN entries only), "turn" (TURN added, by an ICE
  // restart or a fresh connection), "full" (TURN entries from the start, for
  // an older page) or "relay" (an older host's relay-only retry).
  makeConnection(peerId, stage, isOfferer, attempt, isProbe = false) {
    let configuration = { iceServers: this.stunOnlyIceServers(), iceTransportPolicy: "all" };
    if (stage === "relay") configuration = { iceServers: this.iceServers, iceTransportPolicy: "relay" };
    else if (stage === "full" || stage === "turn") configuration = { iceServers: this.iceServers, iceTransportPolicy: "all" };
    const pc = new RTCPeerConnection(configuration);
    const connection = {
      peerId, stage, isOfferer, attempt, pc, isProbe, generation: 0,
      channels: {}, isOpen: false, hasRemoteDescription: false,
      listOfPendingCandidates: [], listOfOutgoingCandidates: [], candidateTimer: null, timer: null,
      signalSteps: Promise.resolve(), probeTimer: null, peerFeatures: null, wasProbe: isProbe,
      offeredAt: 0, answeredAt: 0,
      unconfirmedBySeq: new Map(),
      path: null, candidateTypes: null,
    };
    pc.onicecandidate = (event) => { if (event.candidate) this.queueCandidate(connection, event.candidate.toJSON()); };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === "failed") this.failed(connection, "connection failed");
    };
    if (isProbe) this.probesByPeer.set(peerId, connection);
    else this.connections.set(peerId, connection);
    return connection;
  }

  // ICE or signaling failed: a direct try adds TURN, a probe gives up, a
  // screen whose host can restart waits for the restart, and anything else
  // is lost.
  failed(connection, reason) {
    if (connection.isProbe) {
      this.probeFailed(connection, reason);
      return;
    }
    const isDirectTry = !connection.isOpen && connection.stage === "direct" && this.hasTurn() && this.isCurrent(connection);
    if (isDirectTry && connection.isOfferer) {
      this.addTurn(connection, reason);
      return;
    }
    if (isDirectTry && !connection.isOfferer && this.supports(connection, "ice_restart")) {
      // The host adds TURN by restarting this connection: keep it, and give
      // the restart offer the connect timeout to arrive.
      if (connection.isWaitingForRestart) return;
      connection.isWaitingForRestart = true;
      clearTimeout(connection.timer);
      this.note(connection.peerId, `${reason}; waiting for the host's TURN restart`);
      connection.timer = setTimeout(() => {
        if (this.isCurrent(connection) && connection.stage === "direct") this.lost(connection, `${reason}, and no TURN restart came`);
      }, CONNECT_TIMEOUT_MS);
      return;
    }
    this.lost(connection, reason);
  }

  attachChannel(connection, channel) {
    connection.channels[channel.label] = channel;
    channel.onopen = () => this.checkOpen(connection);
    channel.onclose = () => {
      if (connection.isProbe) this.probeFailed(connection, `${channel.label} channel closed`);
      else if (!connection.isOfferer && this.takeOverFromProbe(connection)) return;
      else this.lost(connection, `${channel.label} channel closed`);
    };
    channel.onmessage = (event) => {
      if (typeof event.data !== "string") return;
      let message;
      try { message = JSON.parse(event.data); } catch { return; }
      if (!message || typeof message.kind !== "string") return;
      if (connection.isProbe && !connection.isOfferer) {
        // The host sends on a probe only after it moved there, so the first
        // message on it is the move. The TURN link's close can be lost when
        // the host tears that connection down over TURN.
        const old = this.connections.get(connection.peerId);
        if (old && old !== connection && this.takeOverFromProbe(old)) this.note(connection.peerId, "the host's first message on the probe moved the link");
      }
      if (message.kind === "ack") {
        connection.unconfirmedBySeq.delete(message.seq);
        return;
      }
      if (typeof message.seq === "number" && CONFIRMED_KINDS.has(message.kind)) {
        try { channel.send(JSON.stringify({ kind: "ack", seq: message.seq })); } catch {}
      }
      this.receivedCountByKind[message.kind] = (this.receivedCountByKind[message.kind] || 0) + 1;
      this.onMessage(connection.peerId, message);
    };
  }

  // The screen's side of a swap: the host closed the TURN link because the
  // probe beside it opened. The probe becomes the link, with no close in
  // between, and the TURN link's unconfirmed messages go again on it.
  takeOverFromProbe(old) {
    const peerId = old.peerId;
    const probe = this.probesByPeer.get(peerId);
    if (!probe || !this.isCurrent(old) || !old.isOpen) return false;
    const { positions, game } = probe.channels;
    if (!positions || !game || positions.readyState !== "open" || game.readyState !== "open") return false;
    this.probesByPeer.delete(peerId);
    probe.isProbe = false;
    probe.isOpen = true;
    this.connections.set(peerId, probe);
    old.isOpen = false;
    this.replayUnconfirmed(old);
    this.shutDown(old);
    this.note(peerId, "the host moved to the direct probe; it replaces the TURN link");
    // The path is read when the probe's channels open (checkOpen).
    if (probe.path) this.linkOpened(probe);
    return true;
  }

  remoteDescriptionSet(connection) {
    connection.hasRemoteDescription = true;
    const listOfPending = connection.listOfPendingCandidates.splice(0);
    for (const candidate of listOfPending) connection.pc.addIceCandidate(candidate).catch(() => {});
  }

  queueCandidate(connection, candidate) {
    connection.listOfOutgoingCandidates.push(candidate);
    if (connection.candidateTimer) return;
    // Candidates go out in small batches, so a burst of them costs a few
    // relay messages instead of one each.
    connection.candidateTimer = setTimeout(() => {
      connection.candidateTimer = null;
      if (!this.isLive(connection)) return;
      const candidates = connection.listOfOutgoingCandidates.splice(0);
      if (candidates.length) this.signal("rtc_candidate", connection.peerId, { attempt: connection.attempt, candidates });
    }, CANDIDATE_BATCH_MS);
  }

  checkOpen(connection) {
    if (connection.isOpen || connection.isOpening || !this.isLive(connection)) return;
    const { positions, game } = connection.channels;
    if (!positions || !game || positions.readyState !== "open" || game.readyState !== "open") return;
    connection.isOpening = true;
    clearTimeout(connection.timer);
    if (connection.isProbe) {
      this.readPath(connection).then(() => {
        if (this.isCurrent(connection)) {
          // The screen's side: the host already swapped while the path was read.
          if (connection.isOpen) this.linkOpened(connection);
          return;
        }
        if (this.probesByPeer.get(connection.peerId) !== connection) return;
        if (!connection.isOfferer && connection.isTakingOver && !this.connections.has(connection.peerId)) {
          // The TURN link already closed: this probe is the link now.
          this.probesByPeer.delete(connection.peerId);
          connection.isProbe = false;
          connection.isTakingOver = false;
          this.connections.set(connection.peerId, connection);
          this.note(connection.peerId, `probe open, ${connection.path}; it replaces the closed TURN link`);
          this.linkOpened(connection);
          return;
        }
        if (!connection.isOfferer) {
          // The host decides; it closes the TURN link when it moves.
          this.note(connection.peerId, `probe open, ${connection.path}; waiting for the host to move`);
          return;
        }
        if (connection.path !== "direct") {
          this.probeFailed(connection, `opened on ${connection.path}`);
          return;
        }
        this.note(connection.peerId, "probe found a direct path; it replaces the TURN link");
        this.promoteProbe(connection);
        this.linkOpened(connection);
      });
      return;
    }
    connection.isOpen = true;
    this.readPath(connection).then(() => {
      if (this.isCurrent(connection)) this.linkOpened(connection);
    });
  }

  linkOpened(connection) {
    connection.isOpen = true;
    this.reconnectsByPeer.delete(connection.peerId);
    const openMs = Math.round(performance.now() - (connection.offeredAt || performance.now()));
    this.note(connection.peerId, `open, ${connection.path} (${(connection.candidateTypes || []).join("/")}) in ${openMs} ms`);
    if (!connection.isOfferer) {
      this.report(connection.path);
      // How long a first link took, so relay health can show it per path.
      if (!connection.wasProbe) this.link.send("rtc_open_time", { body: JSON.stringify({ path: connection.path, ms: openMs }) });
    }
    this.onChange(connection.peerId, true);
    this.scheduleDirectProbe(connection);
  }

  // "turn" when either end of the selected candidate pair is a relay candidate.
  async readPath(connection) {
    let path = "direct";
    try {
      const stats = await connection.pc.getStats();
      let pair = null;
      stats.forEach((report) => {
        if (report.type === "transport" && report.selectedCandidatePairId) pair = stats.get(report.selectedCandidatePairId) || pair;
      });
      if (!pair) {
        stats.forEach((report) => {
          if (!pair && report.type === "candidate-pair" && report.state === "succeeded" && report.nominated) pair = report;
        });
      }
      if (pair) {
        const local = stats.get(pair.localCandidateId);
        const remote = stats.get(pair.remoteCandidateId);
        connection.candidateTypes = [local?.candidateType, remote?.candidateType];
        if (local?.candidateType === "relay" || remote?.candidateType === "relay") path = "turn";
      }
    } catch {}
    connection.path = path;
  }

  lost(connection, reason) {
    if (!this.isCurrent(connection)) return;
    const wasOpen = connection.isOpen;
    if (!wasOpen && connection.isOfferer) {
      this.gaveUpOn(connection, reason);
      return;
    }
    const probe = this.probesByPeer.get(connection.peerId);
    if (wasOpen && probe && !connection.isOfferer) {
      // The screen's probe takes over when it opens, or reports the loss if
      // it fails; meanwhile the game goes over the relay.
      probe.isTakingOver = true;
      connection.isOpen = false;
      this.connections.delete(connection.peerId);
      this.shutDown(connection);
      this.note(connection.peerId, `TURN link closed (${reason}); the probe takes over`);
      return;
    }
    this.lostLink(connection, reason);
  }

  lostLink(connection, reason) {
    const wasOpen = connection.isOpen || connection.isTakingOver;
    this.connections.delete(connection.peerId);
    if (connection.isTakingOver) {
      if (!connection.isOfferer) this.report("websocket");
      this.onChange(connection.peerId, false);
    }
    this.shutDown(connection); // tells the relay and the game, when it was open
    this.note(connection.peerId, `lost: ${reason}`);
    if (!wasOpen) return;
    // A probe on its way takes over, or relinks if it gives up.
    if (this.probesByPeer.has(connection.peerId)) return;
    // A guest that is still here gets a fresh link (a phone that changed
    // networks, say); one that left was already forgotten.
    const count = this.reconnectsByPeer.get(connection.peerId) || 0;
    if (connection.isOfferer && this.wantedPeers.has(connection.peerId) && count < MAX_RECONNECTS_AFTER_LOSS) {
      this.reconnectsByPeer.set(connection.peerId, count + 1);
      setTimeout(() => {
        if (this.wantedPeers.has(connection.peerId) && !this.connections.has(connection.peerId)) this.openTo(connection.peerId);
      }, RECONNECT_AFTER_LOSS_MS);
    }
  }

  // The host's attempt did not open, TURN included: the screen stays on the
  // relay WebSocket. An older page's full try gets its relay-only retry first.
  gaveUpOn(connection, reason) {
    if (connection.isProbe) {
      this.probeFailed(connection, reason);
      return;
    }
    if (!this.isCurrent(connection) || connection.isOpen) return;
    const peerId = connection.peerId;
    this.close(peerId);
    this.note(peerId, `gave up (${connection.stage}): ${reason}`);
    // Tell the screen, so it closes its side now instead of waiting for ICE to fail.
    if (connection.isOfferer && reason !== "declined") this.signal("rtc_offer", peerId, { attempt: connection.attempt, closed: true });
    const isOlderPage = connection.isOfferer && this.olderPeers.has(peerId) && (connection.stage === "full" || connection.stage === "direct");
    if (isOlderPage && reason !== "declined" && this.hasTurn() && this.wantedPeers.has(peerId)) {
      this.openTo(peerId, "relay");
      return;
    }
    this.onChange(peerId, false);
  }

  shutDown(connection) {
    clearTimeout(connection.timer);
    clearTimeout(connection.candidateTimer);
    clearTimeout(connection.probeTimer);
    for (const channel of Object.values(connection.channels)) {
      channel.onclose = null;
      try { channel.close(); } catch {}
    }
    connection.pc.onconnectionstatechange = null;
    try { connection.pc.close(); } catch {}
    if (connection.unconfirmedBySeq.size) {
      const listOfUnsent = [...connection.unconfirmedBySeq.values()];
      connection.unconfirmedBySeq.clear();
      this.onUnsent(connection.peerId, listOfUnsent);
    }
    if (connection.isOpen) {
      connection.isOpen = false;
      if (!connection.isOfferer) this.report("websocket");
      this.onChange(connection.peerId, false);
    }
  }

  isCurrent(connection) {
    return this.connections.get(connection.peerId) === connection;
  }

  // The link itself, or the probe beside it.
  isLive(connection) {
    return this.isCurrent(connection) || this.probesByPeer.get(connection.peerId) === connection;
  }

  // A guest or TV tells the relay how it reaches the host, so the relay
  // stops (or starts again) sending it worlds and positions.
  report(path) {
    this.reportedPath = path;
    this.link.send("rtc_status", { body: path });
  }

  // kind is "rtc_offer", "rtc_answer" or "rtc_candidate" (the names the
  // logic below grew up with); on the wire it is one direct_link_signal.
  signal(kind, toId, body) {
    const signal = SIGNAL_BY_OLD_KIND[kind];
    this.link.send(DIRECT_LINK_SIGNAL_KIND, { to_player_id: toId, body: JSON.stringify({ signal, data: JSON.stringify(body) }) });
  }

  note(peerId, text) {
    this.log.push(`${Math.round(performance.now())} ${peerId}: ${text}`);
    if (this.log.length > 60) this.log.splice(0, this.log.length - 60);
  }
}

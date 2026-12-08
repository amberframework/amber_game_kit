// Lifted from Woodshop/Quest web/js/link.js; the game name now comes from the
// caller (meta tag `<game>-tls-relay-port`, sessionStorage keys `<game>.relayRoute`).
//
// The live connection to the co-op relay. Reconnects on its own when a phone
// wakes up or the network blinks, and replays the join so play resumes.
//
// The relay has two routes. The TLS route goes straight to the relay's own
// TLS 1.3 listener (wss://<host>:<tls port>/<game>/ws through
// Cloudflare) and costs the server less; the page's own route (443, through
// Caddy) is the fallback. A screen tries the TLS route first, gives it
// TLS_ROUTE_CONNECT_TIMEOUT_MS to open, and falls back on a timeout or a
// failure. Before its first socket the TLS route runs a warm-up fetch of at
// most WARM_UP_TIMEOUT_MS, so on a network that silently drops the TLS port
// the first fallback can take WARM_UP_TIMEOUT_MS + TLS_ROUTE_CONNECT_TIMEOUT_MS
// (4.5 s), once per tab session. The first route that opens is kept for the
// rest of the tab's session (sessionStorage), so a reconnect goes straight to it.
//
// A route can open and still not carry a game: a network that lets the TLS
// handshake through but cuts long flows. An open that closes within
// SHORT_LIVED_OPEN_MS counts against its route and does not reset the
// reconnect backoff; after SHORT_LIVED_OPENS_BEFORE_DEMOTION of them the
// TLS route is demoted and the next route is remembered instead. A tab that
// remembers the page's route tries the TLS route again on a reconnect once
// RETRY_TLS_ROUTE_AFTER_MS have passed, so one slow first handshake does not
// cost the whole session.
//
// Two relay answers are handled here for every game:
// - `seat_moved`: this phone's player sat down on a newer socket (another
//   tab or window of the same browser). The relay closes this socket next;
//   the link stops for good (no reconnect) and reports the status
//   "seat_moved", so the page can say the game is open elsewhere.
// - `no_room` after a relay restart (design 5.4): rooms live in relay
//   memory, so a guest whose rejoin reaches the restarted relay before the
//   host's reopen hears `no_room`. With waitForHost() set up, a phone that
//   was seated in the room keeps the link, reports "waiting_for_host" and
//   sends its join again on a backoff (WAIT_FOR_HOST_FIRST_RETRY_MS doubling
//   to WAIT_FOR_HOST_MAX_RETRY_MS) for up to the game's wait; only then does
//   the page's own `no_room` handler run. The relay counts one code's
//   repeated misses once, so the retries cost no wrong-code allowance.
//
// The back/forward cache (kit issue #9): a page sent away can be kept frozen
// in the browser's back/forward cache with its socket still open, so a host
// that left would keep its seat and the relay would never promote a guest.
// On a `pagehide` that puts the page in the cache (`event.persisted`), the
// link lets go of the room: it stops reconnecting at once and closes its
// socket once the pagehide is over, on the document's `freeze` or the next
// task, whichever comes first. So every pagehide listener of the page runs
// first and may still send (a final party copy), whatever order the
// listeners were added in. On a `pageshow` that brings the page back from
// the cache, a link that was open when the page left connects again, and
// onOpen sends the page's hello as on any reconnect.
//
// A page that goes for good (its tab closed, a reload, a link away) closes its
// socket itself in its `pagehide`. Left to the browser, the socket of a
// closed tab can stay open long after: on GitHub's hosted Macs, Chrome 158
// often kept one for 23 s (week-relay GK10), and the next player waited that
// much longer to take over the room. No later task runs in such a page, so the
// close cannot wait for one as it does above. Instead the link's listener
// moves behind the page's own each time a socket opens: a `pagehide` listener
// that sends (a final party copy) must be added before connect().

export const TLS_ROUTE_CONNECT_TIMEOUT_MS = 3000;
export const WARM_UP_TIMEOUT_MS = 1500;
export const SHORT_LIVED_OPEN_MS = 10000;
export const SHORT_LIVED_OPENS_BEFORE_DEMOTION = 2;
export const RETRY_TLS_ROUTE_AFTER_MS = 10 * 60 * 1000;
export const WAIT_FOR_HOST_MS = 60_000;
export const WAIT_FOR_HOST_FIRST_RETRY_MS = 500;
export const WAIT_FOR_HOST_MAX_RETRY_MS = 2000;
export const SEAT_MOVED_KIND = "seat_moved";
export const SEAT_MOVED_STATUS = "seat_moved";
export const WAITING_FOR_HOST_STATUS = "waiting_for_host";
export const AWAY_IN_BACK_FORWARD_CACHE_STATUS = "away_in_back_forward_cache";

// The routes to try, best first: [{ name: "tls" | "page", url, warmUpUrl? }].
// The TLS route's warmUpUrl is the kit's warm-up route on the TLS origin
// (<base>warm_up, which the relay answers with 204 and does no work for).
// The TLS listener's port comes from <meta name="<game>-tls-relay-port">;
// an empty port, or the page already on that port, leaves one route.
// ?relay=page or ?relay=tls keeps only that route (for testing).
export function relayRoutes(game, doc = document, loc = location) {
  const base = new URL(doc.baseURI).pathname;
  const pageScheme = loc.protocol === "https:" ? "wss:" : "ws:";
  const pageRoute = { name: "page", url: `${pageScheme}//${loc.host}${base}ws` };
  const tlsPort = doc.querySelector(`meta[name="${game}-tls-relay-port"]`)?.content?.trim() || "";
  const tlsRoute = { name: "tls", url: `wss://${loc.hostname}:${tlsPort}${base}ws`, warmUpUrl: `https://${loc.hostname}:${tlsPort}${base}warm_up` };
  const forced = new URLSearchParams(loc.search).get("relay");
  if (!/^\d+$/.test(tlsPort) || (loc.protocol === "https:" && loc.port === tlsPort)) return [pageRoute];
  if (forced === "page") return [pageRoute];
  if (forced === "tls") return [tlsRoute];
  return [tlsRoute, pageRoute];
}

function rememberedRouteName(game) {
  try { return sessionStorage.getItem(`${game}.relayRoute`); } catch { return null; }
}

function rememberedRouteAgeMs(game) {
  // No stamp (a route remembered before stamps) counts as just remembered.
  try {
    const rememberedAt = Number(sessionStorage.getItem(`${game}.relayRouteAt`));
    return rememberedAt > 0 ? Date.now() - rememberedAt : 0;
  } catch { return 0; }
}

function rememberRouteName(game, name) {
  try {
    sessionStorage.setItem(`${game}.relayRoute`, name);
    sessionStorage.setItem(`${game}.relayRouteAt`, String(Date.now()));
  } catch {}
}

// The warm-up before the first socket on a route with a warmUpUrl: a
// credentialed no-cors fetch, so the browser holds a connection to that
// origin (an HTTP/2 one where the server offers h2) for the socket to use.
function fetchToWarmUp(url) {
  return fetch(url, { credentials: "include", mode: "no-cors", cache: "no-store" });
}

export class RelayLink {
  // `game` names the storage keys; `routes` is relayRoutes(game)'s list, or one URL string.
  // webSocketClass is for specs; pages leave it to the browser's WebSocket.
  // warmUpFetch(url) is the warm-up's fetch (specs pass their own);
  // warmUpTimeoutMs caps how long a socket waits for it.
  constructor(game, routes, { connectTimeoutMs = TLS_ROUTE_CONNECT_TIMEOUT_MS, shortLivedOpenMs = SHORT_LIVED_OPEN_MS,
    retryTlsRouteAfterMs = RETRY_TLS_ROUTE_AFTER_MS, webSocketClass = null, warmUpFetch = fetchToWarmUp,
    warmUpTimeoutMs = WARM_UP_TIMEOUT_MS } = {}) {
    this.webSocketClass = webSocketClass;
    this.warmUpFetch = warmUpFetch;
    this.warmUpTimeoutMs = warmUpTimeoutMs;
    // null before the link's one warm-up, "warming" while it runs, "done"
    // once it settled or ran out of time.
    this.warmUpState = null;
    this.isSeatMoved = false;
    // True from a persisted pagehide of a link that was open until its pageshow.
    this.isAwayInBackForwardCache = false;
    this.leavingTimer = null;
    this.hostWait = null;
    this.game = game;
    this.routes = typeof routes === "string" ? [{ name: "page", url: routes }] : routes;
    this.connectTimeoutMs = connectTimeoutMs;
    this.shortLivedOpenMs = shortLivedOpenMs;
    this.retryTlsRouteAfterMs = retryTlsRouteAfterMs;
    this.shortLivedOpenCountByRoute = {};
    this.route = null; // the route of the current socket
    this.routeLog = []; // [{ name, outcome }] for every attempt, for the playtest
    this.socket = null;
    this.handlers = new Map();
    this.receivedCountByKind = {};
    this.wantOpen = false;
    this.retryMs = 500;
    this.onOpen = () => {};
    this.onStatus = () => {};
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible" && this.wantOpen && !this.isOpen()) this.connect();
    });
    window.addEventListener("online", () => { if (this.wantOpen && !this.isOpen()) this.connect(); });
    window.addEventListener("pagehide", (event) => { if (event.persisted) this.leaveForBackForwardCache(); });
    this.onPageGone = (event) => { if (!event.persisted) this.leaveForGood(); };
    this.listenLastForPageGone();
    window.addEventListener("pageshow", (event) => { if (event.persisted) this.returnFromBackForwardCache(); });
    document.addEventListener("freeze", () => this.closeAfterLeaving());
  }

  // The page went into the back/forward cache: no reconnect from here, and
  // the socket closes once every pagehide listener has run (the page may
  // still send from its own). A link that was not open stays as it was.
  leaveForBackForwardCache() {
    if (!this.wantOpen || this.isSeatMoved) return;
    this.isAwayInBackForwardCache = true;
    this.wantOpen = false;
    if (this.hostWait) clearTimeout(this.hostWait.timer);
    clearTimeout(this.leavingTimer);
    this.leavingTimer = setTimeout(() => this.closeAfterLeaving(), 0);
  }

  // Listeners run in the order they were added, so adding this one again puts
  // it behind every pagehide listener the page has by now.
  listenLastForPageGone() {
    window.removeEventListener("pagehide", this.onPageGone);
    window.addEventListener("pagehide", this.onPageGone);
  }

  // The page is going away for good: closes the socket now, with no reconnect.
  leaveForGood() {
    const socket = this.socket;
    // Cleared first, so this close is not judged as one of the route's.
    this.socket = null;
    this.stop();
    if (socket) { try { socket.close(); } catch {} }
  }

  // Closes the socket of a link that left for the back/forward cache.
  closeAfterLeaving() {
    clearTimeout(this.leavingTimer);
    this.leavingTimer = null;
    if (!this.isAwayInBackForwardCache || this.wantOpen) return;
    const socket = this.socket;
    this.socket = null;
    if (socket) { try { socket.close(); } catch {} }
    this.onStatus(AWAY_IN_BACK_FORWARD_CACHE_STATUS);
  }

  // The page came back from the back/forward cache: a link that left it
  // connects again and onOpen sends the page's hello.
  returnFromBackForwardCache() {
    if (!this.isAwayInBackForwardCache) return;
    this.isAwayInBackForwardCache = false;
    clearTimeout(this.leavingTimer);
    this.leavingTimer = null;
    this.connect();
  }

  on(kind, handler) { this.handlers.set(kind, handler); }

  // Rides out a relay restart for a phone that was seated in its room
  // (design 5.4). isSeatedBefore() answers whether this phone held a seat
  // there (a welcome this session, or a stored seat token); sendJoin()
  // sends the join again. A `no_room` within waitMs of the first one is
  // answered by a later join instead of the page's `no_room` handler; a
  // `welcome` ends the wait.
  waitForHost({ isSeatedBefore, sendJoin, waitMs = WAIT_FOR_HOST_MS, firstRetryMs = WAIT_FOR_HOST_FIRST_RETRY_MS,
    maxRetryMs = WAIT_FOR_HOST_MAX_RETRY_MS }) {
    this.hostWait = { isSeatedBefore, sendJoin, waitMs, firstRetryMs, maxRetryMs, startedAt: null, retryMs: firstRetryMs, timer: null, hasGivenUp: false };
  }

  // True while a no_room is being waited out; false once the wait is over
  // (the page's own no_room handler then runs).
  keepWaitingForHost() {
    const wait = this.hostWait;
    if (!wait || wait.hasGivenUp || !wait.isSeatedBefore()) return false;
    const now = Date.now();
    if (wait.startedAt === null) wait.startedAt = now;
    if (now - wait.startedAt >= wait.waitMs) {
      wait.hasGivenUp = true;
      return false;
    }
    this.onStatus(WAITING_FOR_HOST_STATUS);
    clearTimeout(wait.timer);
    wait.timer = setTimeout(() => { if (this.isOpen() && this.hostWait === wait) wait.sendJoin(); }, wait.retryMs);
    wait.retryMs = Math.min(wait.retryMs * 2, wait.maxRetryMs);
    return true;
  }

  // A welcome ends any wait for the host; the next restart waits afresh.
  endWaitForHost() {
    const wait = this.hostWait;
    if (!wait) return;
    clearTimeout(wait.timer);
    Object.assign(wait, { startedAt: null, retryMs: wait.firstRetryMs, timer: null, hasGivenUp: false });
  }

  // Stops the link for good: no reconnect on close, wake or network return.
  stop() {
    this.wantOpen = false;
    this.isAwayInBackForwardCache = false;
    clearTimeout(this.leavingTimer);
    this.leavingTimer = null;
    if (this.hostWait) clearTimeout(this.hostWait.timer);
    if (this.socket) { try { this.socket.close(); } catch {} }
  }

  isOpen() { return this.socket && this.socket.readyState === WebSocket.OPEN; }

  // Where a fresh connection starts: the route that worked this session,
  // else the best one. A remembered fallback gives the best route another
  // try once it is RETRY_TLS_ROUTE_AFTER_MS old.
  firstRouteIndex() {
    const remembered = this.routes.findIndex((route) => route.name === rememberedRouteName(this.game));
    if (remembered > 0 && rememberedRouteAgeMs(this.game) >= this.retryTlsRouteAfterMs) return 0;
    return remembered >= 0 ? remembered : 0;
  }

  connect() {
    if (this.isSeatMoved) return;
    this.wantOpen = true;
    if (this.warmUpState === "warming") return;
    if (this.socket && (this.socket.readyState === WebSocket.OPEN || this.socket.readyState === WebSocket.CONNECTING)) return;
    this.onStatus("connecting");
    this.openRoute(this.firstRouteIndex());
  }

  // Opens the route at index. A route with a warmUpUrl waits for the link's
  // one warm-up first, at most warmUpTimeoutMs; a failed or slow warm-up
  // still opens the route. Chrome carries a WebSocket over HTTP/2 (RFC 8441)
  // only on an HTTP/2 connection it already holds to that origin, so a page
  // served from another origin (Caddy on 443) would otherwise open the TLS
  // route over HTTP/1.1.
  openRoute(index) {
    const route = this.routes[index];
    if (route.warmUpUrl && this.warmUpState === null) {
      this.warmUpState = "warming";
      let timer = null;
      const ranOutOfTime = new Promise((resolve) => { timer = setTimeout(resolve, this.warmUpTimeoutMs); });
      const warmUp = Promise.resolve().then(() => this.warmUpFetch(route.warmUpUrl)).catch(() => {});
      Promise.race([warmUp, ranOutOfTime]).then(() => {
        clearTimeout(timer);
        this.warmUpState = "done";
        if (this.wantOpen && !this.isSeatMoved) this.openRoute(index);
      });
      return;
    }
    const SocketClass = this.webSocketClass || WebSocket;
    const socket = new SocketClass(route.url);
    const hasFallback = index + 1 < this.routes.length;
    let isOpened = false;
    let openedAt = 0;
    let isAbandoned = false;
    this.socket = socket;
    this.route = route.name;
    // Moves on to the next route; the abandoned socket's own events are ignored.
    const fallBack = (outcome) => {
      if (isAbandoned || this.socket !== socket) return;
      isAbandoned = true;
      this.routeLog.push({ name: route.name, outcome });
      try { socket.close(); } catch {}
      this.openRoute(index + 1);
    };
    const timer = hasFallback ? setTimeout(() => { if (!isOpened) fallBack("timeout"); }, this.connectTimeoutMs) : null;
    socket.addEventListener("open", () => {
      if (isAbandoned) return;
      isOpened = true;
      openedAt = Date.now();
      clearTimeout(timer);
      this.routeLog.push({ name: route.name, outcome: "open" });
      rememberRouteName(this.game, route.name);
      this.listenLastForPageGone();
      this.onStatus("online");
      this.onOpen();
    });
    socket.addEventListener("message", (event) => {
      if (isAbandoned || this.socket !== socket || typeof event.data !== "string" || event.data[0] !== "{") return;
      let envelope;
      try { envelope = JSON.parse(event.data); } catch { return; }
      this.receivedCountByKind[envelope.kind] = (this.receivedCountByKind[envelope.kind] || 0) + 1;
      if (envelope.kind === SEAT_MOVED_KIND) {
        this.isSeatMoved = true;
        this.stop();
        this.onStatus(SEAT_MOVED_STATUS);
      }
      if (envelope.kind === "no_room" && this.keepWaitingForHost()) return;
      if (envelope.kind === "welcome") this.endWaitForHost();
      const handler = this.handlers.get(envelope.kind);
      if (handler) handler(envelope);
    });
    socket.addEventListener("close", () => {
      if (isAbandoned || this.socket !== socket) return;
      clearTimeout(timer);
      if (this.isSeatMoved) return;
      if (!isOpened && hasFallback) { fallBack("failed"); return; }
      if (!isOpened) this.routeLog.push({ name: route.name, outcome: "failed" });
      if (isOpened) this.judgeOpenLifetime(route, index, Date.now() - openedAt);
      this.onStatus("offline");
      if (!this.wantOpen) return;
      setTimeout(() => { if (this.wantOpen && !this.isOpen()) this.connect(); }, this.retryMs);
      this.retryMs = Math.min(this.retryMs * 2, 4000);
    });
  }

  // A socket that stayed open resets the backoff; one that closed within
  // shortLivedOpenMs counts as a failure of its route, and enough of them
  // demote a route that has a fallback behind it.
  judgeOpenLifetime(route, index, livedMs) {
    if (livedMs >= this.shortLivedOpenMs) {
      this.retryMs = 500;
      this.shortLivedOpenCountByRoute[route.name] = 0;
      return;
    }
    const count = (this.shortLivedOpenCountByRoute[route.name] || 0) + 1;
    this.shortLivedOpenCountByRoute[route.name] = count;
    this.routeLog.push({ name: route.name, outcome: "short_lived" });
    if (count >= SHORT_LIVED_OPENS_BEFORE_DEMOTION && index + 1 < this.routes.length) {
      this.shortLivedOpenCountByRoute[route.name] = 0;
      this.routeLog.push({ name: route.name, outcome: "demoted" });
      rememberRouteName(this.game, this.routes[index + 1].name);
    }
  }

  send(kind, fields = {}) {
    if (!this.isOpen()) return false;
    this.socket.send(JSON.stringify({ kind, ...fields }));
    return true;
  }
}

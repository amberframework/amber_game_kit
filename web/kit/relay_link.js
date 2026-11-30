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
// failure. The first route that opens is kept for the rest of the tab's
// session (sessionStorage), so a reconnect goes straight to it.
//
// A route can open and still not carry a game: a network that lets the TLS
// handshake through but cuts long flows. An open that closes within
// SHORT_LIVED_OPEN_MS counts against its route and does not reset the
// reconnect backoff; after SHORT_LIVED_OPENS_BEFORE_DEMOTION of them the
// TLS route is demoted and the next route is remembered instead. A tab that
// remembers the page's route tries the TLS route again on a reconnect once
// RETRY_TLS_ROUTE_AFTER_MS have passed, so one slow first handshake does not
// cost the whole session.

export const TLS_ROUTE_CONNECT_TIMEOUT_MS = 3000;
export const SHORT_LIVED_OPEN_MS = 10000;
export const SHORT_LIVED_OPENS_BEFORE_DEMOTION = 2;
export const RETRY_TLS_ROUTE_AFTER_MS = 10 * 60 * 1000;

// The routes to try, best first: [{ name: "tls" | "page", url }].
// The TLS listener's port comes from <meta name="<game>-tls-relay-port">;
// an empty port, or the page already on that port, leaves one route.
// ?relay=page or ?relay=tls keeps only that route (for testing).
export function relayRoutes(game, doc = document, loc = location) {
  const base = new URL(doc.baseURI).pathname;
  const pageScheme = loc.protocol === "https:" ? "wss:" : "ws:";
  const pageRoute = { name: "page", url: `${pageScheme}//${loc.host}${base}ws` };
  const tlsPort = doc.querySelector(`meta[name="${game}-tls-relay-port"]`)?.content?.trim() || "";
  const tlsRoute = { name: "tls", url: `wss://${loc.hostname}:${tlsPort}${base}ws` };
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

export class RelayLink {
  // `game` names the storage keys; `routes` is relayRoutes(game)'s list, or one URL string.
  constructor(game, routes, { connectTimeoutMs = TLS_ROUTE_CONNECT_TIMEOUT_MS, shortLivedOpenMs = SHORT_LIVED_OPEN_MS,
    retryTlsRouteAfterMs = RETRY_TLS_ROUTE_AFTER_MS } = {}) {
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
  }

  on(kind, handler) { this.handlers.set(kind, handler); }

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
    this.wantOpen = true;
    if (this.socket && (this.socket.readyState === WebSocket.OPEN || this.socket.readyState === WebSocket.CONNECTING)) return;
    this.onStatus("connecting");
    this.openRoute(this.firstRouteIndex());
  }

  openRoute(index) {
    const route = this.routes[index];
    const socket = new WebSocket(route.url);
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
      this.onStatus("online");
      this.onOpen();
    });
    socket.addEventListener("message", (event) => {
      if (isAbandoned || typeof event.data !== "string" || event.data[0] !== "{") return;
      let envelope;
      try { envelope = JSON.parse(event.data); } catch { return; }
      this.receivedCountByKind[envelope.kind] = (this.receivedCountByKind[envelope.kind] || 0) + 1;
      const handler = this.handlers.get(envelope.kind);
      if (handler) handler(envelope);
    });
    socket.addEventListener("close", () => {
      if (isAbandoned || this.socket !== socket) return;
      clearTimeout(timer);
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

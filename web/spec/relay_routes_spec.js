import { describe, it, expect, wait } from "./support/runner.js";
import { RelayLink, relayRoutes, TLS_ROUTE_CONNECT_TIMEOUT_MS, WARM_UP_TIMEOUT_MS } from "../kit/relay_link.js";

// Ports Woodshop tooling/link_fallback_check.mjs (36 checks) onto the kit's
// RelayLink: the TLS route is tried first, a timeout or a failure falls back
// to the page's route, the working route is remembered for the session, and
// ?relay= and the port meta narrow the list. A recording WebSocket stands in
// for the browser's; each scenario runs once, in order, and its examples read
// what it saw. The kit names the storage keys and the port meta after the
// game ("route_spec" here) where Woodshop hard-coded "woodshop". Every link
// gets a warm-up fetch that has already succeeded, so no spec touches the
// network; the TLS route's first socket opens once that warm-up settles.

const GAME = "route_spec";
const ROUTE_KEY = `${GAME}.relayRoute`;
const ROUTE_AT_KEY = `${GAME}.relayRouteAt`;
const TLS_URL = "wss://agentc.consulting:8443/woodshop/ws";
const PAGE_URL = "wss://agentc.consulting/woodshop/ws";
const WARM_UP_URL = "https://agentc.consulting:8443/woodshop/warm_up";

class RecordingSocket {
  static listOfSockets = [];

  constructor(url) {
    this.url = url;
    this.readyState = WebSocket.CONNECTING;
    this.listenersByKind = {};
    this.listOfSent = [];
    RecordingSocket.listOfSockets.push(this);
  }

  addEventListener(kind, listener) { (this.listenersByKind[kind] ||= []).push(listener); }
  emit(kind, event = {}) { (this.listenersByKind[kind] || []).forEach((listener) => listener(event)); }
  send(text) { this.listOfSent.push(text); }
  close() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
    this.emit("close");
  }

  // What the spec does to it: the server answers, or the connection fails.
  accept() { this.readyState = WebSocket.OPEN; this.emit("open"); }
  refuse() { this.readyState = WebSocket.CLOSED; this.emit("error"); this.emit("close"); }
}

const lastSocket = () => RecordingSocket.listOfSockets.at(-1);
const socketUrls = () => RecordingSocket.listOfSockets.map((socket) => socket.url).join(" ");

// A stand-in document: its base URI and the TLS port meta.
function pageDocument(tlsPort = "8443", baseUri = "https://agentc.consulting/woodshop/") {
  return {
    baseURI: baseUri,
    querySelector: (selector) => (selector === `meta[name="${GAME}-tls-relay-port"]` && tlsPort !== null ? { content: tlsPort } : null),
  };
}

function pageAt(href) {
  const url = new URL(href);
  return { protocol: url.protocol, host: url.host, hostname: url.hostname, port: url.port, search: url.search };
}

const productionRoutes = () => relayRoutes(GAME, pageDocument(), pageAt("https://agentc.consulting/woodshop/"));

function forgetRememberedRoute() {
  sessionStorage.removeItem(ROUTE_KEY);
  sessionStorage.removeItem(ROUTE_AT_KEY);
}

function freshLink(options = {}) {
  RecordingSocket.listOfSockets = [];
  forgetRememberedRoute();
  const link = new RelayLink(GAME, productionRoutes(), { connectTimeoutMs: 40, webSocketClass: RecordingSocket,
    warmUpFetch: () => Promise.resolve(), ...options });
  const listOfStatuses = [];
  link.onStatus = (status) => listOfStatuses.push(status);
  link.onOpenCount = 0;
  link.onOpen = () => { link.onOpenCount += 1; };
  return { link, listOfStatuses };
}

// Connects and lets the link's warm-up settle, so its first socket exists.
async function connectPastWarmUp(link) {
  link.connect();
  await wait(0);
}

// Runs `walk` once (the first example to ask) and hands every example its record.
function scenario(walk) {
  let promise = null;
  return () => (promise ||= walk());
}

const tlsOpens = scenario(async () => {
  const { link, listOfStatuses } = freshLink();
  await connectPastWarmUp(link);
  const seen = { firstUrl: lastSocket().url };
  lastSocket().accept();
  seen.isUsed = link.isOpen() && link.route === "tls" && listOfStatuses.at(-1) === "online" && link.onOpenCount === 1;
  seen.remembered = sessionStorage.getItem(ROUTE_KEY);
  await wait(80);
  seen.isStillOpen = link.isOpen() && RecordingSocket.listOfSockets.length === 1;
  link.stop();
  return seen;
});

const tlsHangs = scenario(async () => {
  const { link } = freshLink();
  await connectPastWarmUp(link);
  const tlsSocket = lastSocket();
  await wait(70);
  const seen = { urls: socketUrls(), tlsState: tlsSocket.readyState };
  lastSocket().accept();
  seen.pageOpen = { isOpen: link.isOpen(), route: link.route, remembered: sessionStorage.getItem(ROUTE_KEY) };
  tlsSocket.emit("open");
  seen.isLateOpenIgnored = link.socket === lastSocket() && link.onOpenCount === 1;
  seen.routeLog = link.routeLog.slice();
  link.stop();
  return seen;
});

const tlsRefused = scenario(async () => {
  const { link, listOfStatuses } = freshLink();
  await connectPastWarmUp(link);
  lastSocket().refuse();
  const seen = { urls: socketUrls(), statuses: listOfStatuses.slice() };
  lastSocket().accept();
  seen.carries = { isOpen: link.isOpen(), route: link.route };
  lastSocket().close();
  seen.lastStatus = listOfStatuses.at(-1);
  await wait(600);
  seen.reconnectUrls = socketUrls();
  lastSocket().accept();
  link.send("join", { code: "ABCD" });
  seen.sentCount = lastSocket().listOfSent.length;
  link.stop();
  return seen;
});

const rememberedTlsStops = scenario(async () => {
  const { link } = freshLink({ connectTimeoutMs: 2000 });
  await connectPastWarmUp(link);
  lastSocket().accept();
  lastSocket().close();
  await wait(600);
  const seen = { reconnectUrls: socketUrls(), reconnectUrl: lastSocket().url };
  lastSocket().refuse();
  seen.fallbackUrl = lastSocket().url;
  lastSocket().accept();
  seen.remembered = sessionStorage.getItem(ROUTE_KEY);
  link.stop();
  return seen;
});

const lastRouteRetries = scenario(async () => {
  const { link, listOfStatuses } = freshLink();
  sessionStorage.setItem(ROUTE_KEY, "page");
  link.connect();
  const seen = { firstUrl: lastSocket().url };
  lastSocket().refuse();
  seen.afterFailure = { status: listOfStatuses.at(-1), socketCount: RecordingSocket.listOfSockets.length };
  await wait(600);
  seen.retry = { url: lastSocket().url, socketCount: RecordingSocket.listOfSockets.length };
  link.wantOpen = false;
  lastSocket().refuse();
  return seen;
});

const shortLivedOpens = scenario(async () => {
  const { link } = freshLink({ connectTimeoutMs: 2000, shortLivedOpenMs: 10000 });
  await connectPastWarmUp(link);
  lastSocket().accept();
  lastSocket().close();
  const seen = { retryMs: link.retryMs, remembered: sessionStorage.getItem(ROUTE_KEY) };
  await wait(1100);
  seen.reconnectUrl = lastSocket().url;
  lastSocket().accept();
  lastSocket().close();
  seen.rememberedAfterSecond = sessionStorage.getItem(ROUTE_KEY);
  seen.routeLogTail = link.routeLog.slice(-3);
  await wait(2100);
  seen.nextUrl = lastSocket().url;
  seen.urls = socketUrls();
  link.wantOpen = false;
  lastSocket().refuse();
  return seen;
});

// A warm-up the spec settles by hand: every call, and how many sockets
// existed when it came.
function handWarmUp() {
  const record = { listOfCalls: [], settle: null, fail: null };
  record.warmUpFetch = (url) => {
    record.listOfCalls.push({ url, socketCountBefore: RecordingSocket.listOfSockets.length });
    return new Promise((resolve, reject) => { record.settle = resolve; record.fail = reject; });
  };
  return record;
}

const warmUpComesFirst = scenario(async () => {
  const warmUp = handWarmUp();
  const { link, listOfStatuses } = freshLink({ connectTimeoutMs: 2000, warmUpFetch: warmUp.warmUpFetch, warmUpTimeoutMs: 2000 });
  link.connect();
  await wait(20);
  const seen = { whileWarming: { socketCount: RecordingSocket.listOfSockets.length, statuses: listOfStatuses.slice() } };
  link.connect();
  await wait(0);
  seen.afterSecondConnect = { socketCount: RecordingSocket.listOfSockets.length, fetchCount: warmUp.listOfCalls.length };
  warmUp.settle({ type: "opaque" });
  await wait(0);
  seen.afterWarmUp = { urls: socketUrls(), calls: warmUp.listOfCalls.slice() };
  lastSocket().accept();
  lastSocket().close();
  await wait(600);
  seen.reconnect = { urls: socketUrls(), fetchCount: warmUp.listOfCalls.length };
  link.stop();
  return seen;
});

const warmUpFails = scenario(async () => {
  const warmUp = handWarmUp();
  const { link } = freshLink({ warmUpFetch: warmUp.warmUpFetch, warmUpTimeoutMs: 2000 });
  link.connect();
  await wait(0);
  warmUp.fail(new TypeError("Failed to fetch"));
  await wait(0);
  const seen = { urls: socketUrls() };
  lastSocket().accept();
  seen.isOpen = link.isOpen() && link.route === "tls";
  link.stop();
  return seen;
});

const warmUpHangs = scenario(async () => {
  const warmUp = handWarmUp();
  const { link } = freshLink({ warmUpFetch: warmUp.warmUpFetch, warmUpTimeoutMs: 30 });
  link.connect();
  await wait(10);
  const seen = { socketCountAt10Ms: RecordingSocket.listOfSockets.length };
  await wait(40);
  seen.urlsAfterCap = socketUrls();
  lastSocket().accept();
  seen.isOpen = link.isOpen() && link.route === "tls";
  warmUp.settle({ type: "opaque" });
  await wait(0);
  seen.socketCountAfterLateWarmUp = RecordingSocket.listOfSockets.length;
  link.stop();
  return seen;
});

const warmUpStopped = scenario(async () => {
  const warmUp = handWarmUp();
  const { link } = freshLink({ warmUpFetch: warmUp.warmUpFetch, warmUpTimeoutMs: 2000 });
  link.connect();
  await wait(0);
  link.stop();
  warmUp.settle({ type: "opaque" });
  await wait(0);
  return { socketCount: RecordingSocket.listOfSockets.length };
});

describe("relay_link routes (Woodshop link_fallback_check)", () => {
  describe("the route list", () => {
    it("puts the TLS route first, then the page's route", () => {
      expect(productionRoutes().map((route) => route.url)).toEqual([TLS_URL, PAGE_URL]);
    });
    it("gives a phone a short 3000 ms wait on the TLS route", () => {
      expect(TLS_ROUTE_CONNECT_TIMEOUT_MS).toBe(3000);
    });
    it("keeps only the page's route for ?relay=page", () => {
      const routes = relayRoutes(GAME, pageDocument(), pageAt("https://agentc.consulting/woodshop/?relay=page"));
      expect(routes.map((route) => route.name)).toEqual(["page"]);
    });
    it("keeps only the TLS route for ?relay=tls", () => {
      const routes = relayRoutes(GAME, pageDocument(), pageAt("https://agentc.consulting/woodshop/?relay=tls"));
      expect(routes.map((route) => route.name)).toEqual(["tls"]);
    });
    it("gives a page already on the TLS port one route", () => {
      const routes = relayRoutes(GAME, pageDocument("8443", "https://agentc.consulting:8443/woodshop/"), pageAt("https://agentc.consulting:8443/woodshop/"));
      expect(routes.map((route) => route.url)).toEqual([TLS_URL]);
    });
    it("has a plain local page try wss on the same host name, then its own ws route", () => {
      const routes = relayRoutes(GAME, pageDocument("8443", "http://127.0.0.1:3917/woodshop/"), pageAt("http://127.0.0.1:3917/woodshop/"));
      expect(routes.map((route) => route.url)).toEqual(["wss://127.0.0.1:8443/woodshop/ws", "ws://127.0.0.1:3917/woodshop/ws"]);
    });
    it("gives the TLS route a warm-up on the kit's warm_up route at the TLS origin, and the page's route none", () => {
      expect(productionRoutes().map((route) => route.warmUpUrl || null)).toEqual([WARM_UP_URL, null]);
    });
    it("leaves only the page's route for an empty port meta", () => {
      const routes = relayRoutes(GAME, pageDocument(""), pageAt("https://agentc.consulting/woodshop/"));
      expect(routes.map((route) => route.name)).toEqual(["page"]);
    });
  });

  describe("the TLS route opens", () => {
    it("sends the first socket to the TLS route", async () => {
      expect((await tlsOpens()).firstUrl).toBe(TLS_URL);
    });
    it("uses an open TLS route and reports online", async () => {
      expect((await tlsOpens()).isUsed).toBe(true);
    });
    it("remembers the TLS route for the session", async () => {
      expect((await tlsOpens()).remembered).toBe("tls");
    });
    it("never abandons an open TLS route at the timeout", async () => {
      expect((await tlsOpens()).isStillOpen).toBe(true);
    });
  });

  describe("the TLS route hangs (a firewall that drops packets)", () => {
    it("tries the page's route after the connect timeout", async () => {
      expect((await tlsHangs()).urls).toBe(`${TLS_URL} ${PAGE_URL}`);
    });
    it("closes the hung TLS socket", async () => {
      expect((await tlsHangs()).tlsState).toBe(WebSocket.CLOSED);
    });
    it("opens the page's route and remembers it", async () => {
      expect((await tlsHangs()).pageOpen).toEqual({ isOpen: true, route: "page", remembered: "page" });
    });
    it("lets a late open on the abandoned TLS socket change nothing", async () => {
      expect((await tlsHangs()).isLateOpenIgnored).toBe(true);
    });
    it("records the timeout, then the open, in the route log", async () => {
      expect((await tlsHangs()).routeLog).toEqual([{ name: "tls", outcome: "timeout" }, { name: "page", outcome: "open" }]);
    });
  });

  describe("the TLS route is refused", () => {
    it("falls back at once, before the timeout", async () => {
      expect((await tlsRefused()).urls).toBe(`${TLS_URL} ${PAGE_URL}`);
    });
    it("does not report the screen offline while it falls back", async () => {
      expect((await tlsRefused()).statuses.includes("offline")).toBe(false);
    });
    it("carries the screen on the page's route", async () => {
      expect((await tlsRefused()).carries).toEqual({ isOpen: true, route: "page" });
    });
    it("reports offline when the relay drops the socket", async () => {
      expect((await tlsRefused()).lastStatus).toBe("offline");
    });
    it("reconnects straight to the remembered page route", async () => {
      expect((await tlsRefused()).reconnectUrls).toBe(`${TLS_URL} ${PAGE_URL} ${PAGE_URL}`);
    });
    it("sends messages on the page's route", async () => {
      expect((await tlsRefused()).sentCount).toBe(1);
    });
  });

  describe("a remembered TLS route that stops working mid-session", () => {
    it("tries the remembered TLS route first on a reconnect", async () => {
      expect((await rememberedTlsStops()).reconnectUrl).toBe(TLS_URL);
    });
    it("tries the page's route when it fails", async () => {
      expect((await rememberedTlsStops()).fallbackUrl).toBe(PAGE_URL);
    });
    it("remembers the page's route from then on", async () => {
      expect((await rememberedTlsStops()).remembered).toBe("page");
    });
  });

  describe("the page's route is the last one", () => {
    it("tries a remembered page route first", async () => {
      expect((await lastRouteRetries()).firstUrl).toBe(PAGE_URL);
    });
    it("reports offline after a failure on the last route, and waits", async () => {
      expect((await lastRouteRetries()).afterFailure).toEqual({ status: "offline", socketCount: 1 });
    });
    it("retries on the page's route with backoff", async () => {
      expect((await lastRouteRetries()).retry).toEqual({ url: PAGE_URL, socketCount: 2 });
    });
  });

  describe("an open that dies quickly counts against its route", () => {
    it("a TLS open that closes within the short-lived window does not reset the backoff", async () => {
      expect((await shortLivedOpens()).retryMs).toBeGreaterThan(500);
    });
    it("one short-lived open keeps the TLS route remembered", async () => {
      expect((await shortLivedOpens()).remembered).toBe("tls");
    });
    it("the reconnect still tries TLS after one short-lived open", async () => {
      expect((await shortLivedOpens()).reconnectUrl).toBe(TLS_URL);
    });
    it("a second short-lived open demotes the TLS route", async () => {
      const seen = await shortLivedOpens();
      expect(seen.rememberedAfterSecond).toBe("page");
      expect(seen.routeLogTail).toEqual([{ name: "tls", outcome: "open" }, { name: "tls", outcome: "short_lived" }, { name: "tls", outcome: "demoted" }]);
    });
    it("the next reconnect goes to the page's route", async () => {
      expect((await shortLivedOpens()).nextUrl).toBe(PAGE_URL);
    });
  });

  describe("a socket that stays open", () => {
    it("resets the backoff once it outlives the short-lived window", async () => {
      const { link } = freshLink({ connectTimeoutMs: 2000, shortLivedOpenMs: 30 });
      link.retryMs = 4000;
      await connectPastWarmUp(link);
      lastSocket().accept();
      await wait(60);
      link.wantOpen = false;
      lastSocket().close();
      expect(link.retryMs).toBe(500);
    });
  });

  describe("a remembered fallback", () => {
    it("tries TLS first again once the page route was remembered 11 minutes ago", () => {
      freshLink();
      sessionStorage.setItem(ROUTE_KEY, "page");
      sessionStorage.setItem(ROUTE_AT_KEY, String(Date.now() - 11 * 60 * 1000));
      const link = new RelayLink(GAME, productionRoutes(), { connectTimeoutMs: 2000, webSocketClass: RecordingSocket });
      expect(link.firstRouteIndex()).toBe(0);
      forgetRememberedRoute();
    });
    it("keeps a page route remembered a minute ago first", () => {
      freshLink();
      sessionStorage.setItem(ROUTE_KEY, "page");
      sessionStorage.setItem(ROUTE_AT_KEY, String(Date.now() - 60 * 1000));
      const link = new RelayLink(GAME, productionRoutes(), { connectTimeoutMs: 2000, webSocketClass: RecordingSocket });
      expect(link.firstRouteIndex()).toBe(1);
      forgetRememberedRoute();
    });
  });

  describe("the warm-up before the TLS route (Chrome opens a WebSocket over HTTP/2 only on a connection it holds)", () => {
    it("caps the warm-up at 1500 ms", () => {
      expect(WARM_UP_TIMEOUT_MS).toBe(1500);
    });
    it("opens no socket while the warm-up runs, and reports connecting", async () => {
      expect((await warmUpComesFirst()).whileWarming).toEqual({ socketCount: 0, statuses: ["connecting"] });
    });
    it("treats a connect during the warm-up as connecting: no second fetch, no socket", async () => {
      expect((await warmUpComesFirst()).afterSecondConnect).toEqual({ socketCount: 0, fetchCount: 1 });
    });
    it("fetches the TLS origin's warm_up route before the first socket, then opens the TLS route", async () => {
      expect((await warmUpComesFirst()).afterWarmUp).toEqual({ urls: TLS_URL, calls: [{ url: WARM_UP_URL, socketCountBefore: 0 }] });
    });
    it("warms up once per link: a reconnect opens the TLS route at once", async () => {
      expect((await warmUpComesFirst()).reconnect).toEqual({ urls: `${TLS_URL} ${TLS_URL}`, fetchCount: 1 });
    });
    it("still opens the TLS route when the warm-up fails", async () => {
      expect(await warmUpFails()).toEqual({ urls: TLS_URL, isOpen: true });
    });
    it("opens the TLS route once a slow warm-up runs out of time", async () => {
      expect(await warmUpHangs()).toEqual({ socketCountAt10Ms: 0, urlsAfterCap: TLS_URL, isOpen: true, socketCountAfterLateWarmUp: 1 });
    });
    it("opens nothing when the link stopped during the warm-up", async () => {
      expect(await warmUpStopped()).toEqual({ socketCount: 0 });
    });
  });
});

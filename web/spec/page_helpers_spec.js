import { describe, it, expect } from "./support/runner.js";
import { FollowCamera, drawSprite } from "../kit/renderer_helpers.js";
import { ScreenWake } from "../kit/screen_wake.js";
import { Sound } from "../kit/sound.js";
import { RelayLink, relayRoutes } from "../kit/relay_link.js";
import { DirectLinks, p2pModeFromQuery, DIRECT_LINK_SIGNAL_KIND } from "../kit/direct_links.js";

function canvasOf(width, height) {
  const canvas = document.createElement("canvas");
  canvas.style.cssText = `position:fixed;left:0;top:0;width:${width}px;height:${height}px`;
  document.getElementById("fixture").innerHTML = "";
  document.getElementById("fixture").appendChild(canvas);
  canvas.width = width;
  canvas.height = height;
  return canvas;
}

describe("renderer_helpers", () => {
  it("fits a portrait view in whole pixels and centers a small map", () => {
    const camera = new FollowCamera(canvasOf(192, 256), { tileSize: 16 });
    camera.aim(6, 8, { x: 0, y: 0 });
    expect(camera.scale).toBe(2);
    expect(camera.cameraX).toBe((96 - 96) / 2);
    camera.aim(4, 4, { x: 0, y: 0 });
    expect(camera.scale).toBe(3);
    expect(camera.cameraX).toBe((64 - 64) / 2);
  });

  it("follows the focus over a big map, clamped at the edges, and maps the page back to the world", () => {
    const camera = new FollowCamera(canvasOf(192, 256), { tileSize: 16 });
    camera.aim(40, 40, { x: 320, y: 320 });
    expect(camera.scale).toBe(1);
    expect(camera.cameraX).toBe(320 - 96);
    const world = camera.pageToWorld(96, 128);
    expect(world.x).toBeCloseTo(320);
    expect(world.y).toBeCloseTo(320);
    camera.aim(40, 40, { x: 0, y: 0 });
    expect(camera.cameraX).toBe(0);
    const ctx = camera.canvas.getContext("2d");
    camera.apply(ctx);
    expect(camera.recordDrawnPoint(ctx, 10, 20)).toEqual({ pageX: 10, pageY: 20 });
  });

  it("draws sprites at whole pixels, mirrored on request", () => {
    const canvas = canvasOf(8, 4);
    const sheet = document.createElement("canvas");
    sheet.width = 2; sheet.height = 1;
    const sheetCtx = sheet.getContext("2d");
    sheetCtx.fillStyle = "#ff0000"; sheetCtx.fillRect(0, 0, 1, 1);
    sheetCtx.fillStyle = "#0000ff"; sheetCtx.fillRect(1, 0, 1, 1);
    const ctx = canvas.getContext("2d");
    drawSprite(ctx, sheet, { x: 0, y: 0, width: 2, height: 1 }, 0.4, 0);
    drawSprite(ctx, sheet, { x: 0, y: 0, width: 2, height: 1 }, 4, 0, { isMirrored: true });
    const pixel = (x) => Array.from(ctx.getImageData(x, 0, 1, 1).data.slice(0, 3));
    expect(pixel(0)).toEqual([255, 0, 0]);
    expect(pixel(1)).toEqual([0, 0, 255]);
    expect(pixel(4)).toEqual([0, 0, 255]);
    expect(pixel(5)).toEqual([255, 0, 0]);
  });
});

describe("screen_wake", () => {
  it("requests the lock on Join and again when the page comes back", async () => {
    const doc = new EventTarget();
    doc.visibilityState = "visible";
    const listOfRequests = [];
    const nav = { wakeLock: { request: (type) => { const sentinel = { released: false, release: async () => { sentinel.released = true; } }; listOfRequests.push([type, sentinel]); return Promise.resolve(sentinel); } } };
    const wake = new ScreenWake({ nav, doc });
    expect(await wake.request()).toBeTruthy();
    listOfRequests[0][1].released = true; // the browser dropped it when the page hid
    doc.dispatchEvent(new Event("visibilitychange"));
    await Promise.resolve();
    expect(listOfRequests.map(([type]) => type)).toEqual(["screen", "screen"]);
  });

  it("tells the page when the lock is refused", async () => {
    const reasons = [];
    const doc = new EventTarget();
    const wake = new ScreenWake({ nav: { wakeLock: { request: () => Promise.reject(new DOMException("low power", "NotAllowedError")) } }, doc, onRefused: (reason) => reasons.push(reason) });
    expect(await wake.request()).toBeFalsy();
    await new ScreenWake({ nav: {}, doc, onRefused: (reason) => reasons.push(reason) }).request();
    expect(reasons).toEqual(["NotAllowedError", "unsupported"]);
  });
});

describe("sound", () => {
  it("unlocks one shared AudioContext and sets the ambient audio session on a controller phone", () => {
    const nav = { audioSession: { type: "auto" } };
    const store = new Map();
    const storage = { getItem: (key) => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
    const first = new Sound({ game: "quest", nav, storage });
    const second = new Sound({ game: "quest", nav: {}, storage, audioSessionType: null });
    const context = first.unlock();
    expect(nav.audioSession.type).toBe("ambient");
    expect(second.unlock()).toBe(context);
    expect(first.toggleMusic()).toBeFalsy();
    expect(store.get("quest.music")).toBe("off");
    first.play("missing_cue"); // a missing file plays the synthesized blip
  });
});

describe("relay_link and direct_links", () => {
  it("reads the game's TLS port meta tag and names storage by game", () => {
    const doc = document.implementation.createHTMLDocument("x");
    const meta = doc.createElement("meta");
    meta.name = "quest-tls-relay-port";
    meta.content = "2053";
    doc.head.appendChild(meta);
    const routes = relayRoutes("quest", doc, { protocol: "https:", host: "example.test", hostname: "example.test", port: "", search: "" });
    expect(routes.map((route) => route.name)).toEqual(["tls", "page"]);
    expect(routes[0].url.startsWith("wss://example.test:2053")).toBeTruthy();
    expect(relayRoutes("saga", doc, { protocol: "https:", host: "example.test", hostname: "example.test", port: "", search: "" }).length).toBe(1);
    const link = new RelayLink("quest", "ws://127.0.0.1:9/ws");
    expect(link.game).toBe("quest");
    expect(typeof DirectLinks).toBe("function");
    expect(p2pModeFromQuery("?p2p=off")).toBe("off");
  });

  it("sends and reads WebRTC signaling as the relay's one direct_link_signal kind", () => {
    const listOfSent = [];
    const link = { send: (kind, fields) => { listOfSent.push([kind, fields]); return true; } };
    const links = new DirectLinks({ link, mode: "on", onMessage: () => {} });
    links.signal("rtc_offer", "guest-1", { attempt: 1, sdp: "v=0" });
    links.signal("rtc_candidate", "guest-1", { attempt: 1, candidates: [] });
    expect(listOfSent.map(([kind]) => kind)).toEqual([DIRECT_LINK_SIGNAL_KIND, DIRECT_LINK_SIGNAL_KIND]);
    const body = JSON.parse(listOfSent[0][1].body);
    expect(body.signal).toBe("offer");
    expect(typeof body.data).toBe("string");
    expect(JSON.parse(body.data)).toEqual({ attempt: 1, sdp: "v=0" });
    expect(listOfSent[0][1].to_player_id).toBe("guest-1");
    expect(JSON.parse(listOfSent[1][1].body).signal).toBe("candidate");

    const listOfReceived = [];
    links.receiveOffer = (fromId, offer) => listOfReceived.push(["offer", fromId, offer]);
    links.receiveAnswer = (fromId, answer) => listOfReceived.push(["answer", fromId, answer]);
    links.receiveSignal({ kind: DIRECT_LINK_SIGNAL_KIND, player_id: "host-1", body: JSON.stringify({ signal: "answer", data: JSON.stringify({ attempt: 2 }) }) });
    links.receiveSignal({ kind: DIRECT_LINK_SIGNAL_KIND, player_id: "host-1", body: listOfSent[0][1].body });
    links.receiveSignal({ kind: "rtc_offer", player_id: "host-1", body: JSON.stringify({ attempt: 3 }) });
    expect(listOfReceived).toEqual([["answer", "host-1", { attempt: 2 }], ["offer", "host-1", { attempt: 1, sdp: "v=0" }]]);
  });
});

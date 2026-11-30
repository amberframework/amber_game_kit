import { describe, it, expect } from "./support/runner.js";
import { InvitePanel, makeQr, paintQr, sanitizeCode, joinCodeFromLocation, joinUrl, rememberLastCode, lastCode, CODE_LETTERS } from "../kit/invite.js";

const URL_ONE = "https://example.test/quest/?join=BCDF";
const URL_SEVEN = "https://agentc.consulting/woodshop/?join=ZXWV&some=longer-query-to-push-the-version-up-past-seven-0123456789abcdef";
// SHA-256 of the module grid ("1"/"0" rows joined by newlines) that Quest's
// production web/js/qr.js makes for the same text (computed 2026-11-30).
const QUEST_GRID_SHA256 = {
  [URL_ONE]: "3dd74a40d59e458e3d527290cad46c2bec34c32623d6465db8c2765b9d25e126",
  [URL_SEVEN]: "659e30579bfac4053d8d5bf1c2eeca25ef8b8a14ca50f0e6ab7ab8c9c58a522f",
};

async function gridSha256(grid) {
  const text = grid.map((row) => row.map((isDark) => (isDark ? "1" : "0")).join("")).join("\n");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function fakeNavigator({ share = undefined, canShare = undefined, writeText = undefined } = {}) {
  const log = [];
  const nav = { clipboard: { writeText: writeText || ((text) => { log.push(["copy", text]); return Promise.resolve(); }) } };
  if (share) nav.share = (data) => { log.push(["share", data]); return share(data); };
  if (canShare) nav.canShare = canShare;
  return { nav, log };
}

function panelElements() {
  const fixture = document.getElementById("fixture");
  fixture.innerHTML = "";
  const make = (tag) => fixture.appendChild(document.createElement(tag));
  const qrCanvas = make("canvas");
  qrCanvas.style.width = "300px";
  return { codeLabel: make("div"), linkLabel: make("div"), sendButton: make("button"), qrCanvas };
}

describe("invite", () => {
  it("keeps codes to four letters of the shared alphabet", () => {
    expect(CODE_LETTERS).toBe("BCDFGHJKLMNPQRSTVWXZ");
    expect(sanitizeCode("bc-df9x")).toBe("BCDF");
    expect(sanitizeCode("aeiou")).toBe("");
    expect(sanitizeCode("lmnp")).toBe("LMNP");
    expect(sanitizeCode(null)).toBe("");
  });

  it("reads ?join= and builds the join link", () => {
    expect(joinCodeFromLocation({ search: "?join=qrst" })).toBe("QRST");
    expect(joinCodeFromLocation({ search: "?join=QR" })).toBeNull();
    expect(joinCodeFromLocation({ search: "" })).toBeNull();
    expect(joinUrl("BCDF", { origin: "https://example.test", basePath: "/quest/" })).toBe(URL_ONE);
  });

  it("remembers the last code per game", () => {
    const store = new Map();
    const storage = { getItem: (key) => store.get(key) ?? null, setItem: (key, value) => store.set(key, value) };
    rememberLastCode("quest", "BCDF", storage);
    expect(store.get("quest.last_code")).toBe("BCDF");
    expect(lastCode("quest", storage)).toBe("BCDF");
    expect(lastCode("saga", storage)).toBeNull();
  });

  it("sends through the share sheet when navigator.share exists", async () => {
    const { nav, log } = fakeNavigator({ share: () => Promise.resolve(), canShare: () => true });
    const panel = new InvitePanel({ code: "BCDF", url: URL_ONE, title: "Quest", text: "Join my game", nav, elements: panelElements() });
    panel.render();
    expect(panel.elements.sendButton.textContent).toBe("Send invite");
    expect(await panel.send()).toBe("shared");
    expect(log).toEqual([["share", { title: "Quest", text: "Join my game", url: URL_ONE }]]);
  });

  it("answers dismissed when the player closes the share sheet, without copying", async () => {
    const { nav, log } = fakeNavigator({ share: () => Promise.reject(new DOMException("closed", "AbortError")) });
    const panel = new InvitePanel({ code: "BCDF", url: URL_ONE, nav });
    expect(await panel.send()).toBe("dismissed");
    expect(log.map((entry) => entry[0])).toEqual(["share"]);
  });

  it("copies the link where there is no share sheet", async () => {
    const { nav, log } = fakeNavigator();
    const panel = new InvitePanel({ code: "BCDF", url: URL_ONE, nav, elements: panelElements() });
    panel.render();
    expect(panel.elements.sendButton.textContent).toBe("Copy link");
    expect(await panel.send()).toBe("copied");
    expect(log).toEqual([["copy", URL_ONE]]);
  });

  it("copies when canShare refuses the link", async () => {
    const { nav, log } = fakeNavigator({ share: () => Promise.resolve(), canShare: () => false });
    const panel = new InvitePanel({ code: "BCDF", url: URL_ONE, nav });
    expect(panel.sendLabel()).toBe("Copy link");
    expect(await panel.send()).toBe("copied");
    expect(log.map((entry) => entry[0])).toEqual(["copy"]);
  });

  it("selects the link text when the clipboard refuses", async () => {
    const { nav } = fakeNavigator({ writeText: () => Promise.reject(new DOMException("no", "NotAllowedError")) });
    const elements = panelElements();
    const panel = new InvitePanel({ code: "BCDF", url: URL_ONE, nav, elements });
    panel.render();
    expect(await panel.send()).toBe("copy_failed");
    expect(getSelection().toString()).toBe(URL_ONE);
  });

  it("shows the code in large letters and the link", () => {
    const { nav } = fakeNavigator();
    const elements = panelElements();
    new InvitePanel({ code: "QRST", url: URL_ONE, nav, elements }).render();
    expect(elements.codeLabel.textContent).toBe("QRST");
    expect(elements.linkLabel.textContent).toBe(URL_ONE);
  });

  it("makes the same QR modules as Quest's production encoder (versions 1 to 10)", async () => {
    for (const [text, sha] of Object.entries(QUEST_GRID_SHA256)) expect(await gridSha256(makeQr(text))).toBe(sha);
    expect(makeQr(URL_ONE).length).toBe(29);
    expect(makeQr(URL_SEVEN).length).toBe(45);
  });

  it("draws finder patterns in three corners", () => {
    const grid = makeQr(URL_ONE);
    const size = grid.length;
    for (const [left, top] of [[0, 0], [size - 7, 0], [0, size - 7]]) {
      expect(grid[top][left]).toBe(true);
      expect(grid[top + 1][left + 1]).toBe(false);
      expect(grid[top + 3][left + 3]).toBe(true);
    }
  });

  it("paints the QR to fill the panel width with a quiet zone and chosen colors", () => {
    const elements = panelElements();
    const canvas = elements.qrCanvas;
    const { modules, pixelsPerModule } = paintQr(canvas, URL_ONE, { widthPx: 300, quietZone: 4, dark: "#102030", light: "#f0e0d0" });
    expect(pixelsPerModule).toBe(Math.floor(300 / (29 + 8)));
    expect(canvas.width).toBe((29 + 8) * pixelsPerModule);
    const ctx = canvas.getContext("2d");
    expect(Array.from(ctx.getImageData(1, 1, 1, 1).data)).toEqual([0xf0, 0xe0, 0xd0, 255]);
    const darkPixel = ctx.getImageData(4 * pixelsPerModule + 1, 4 * pixelsPerModule + 1, 1, 1).data;
    expect(modules[0][0]).toBe(true);
    expect(Array.from(darkPixel)).toEqual([0x10, 0x20, 0x30, 255]);
  });

  it("render() sizes the QR canvas from its displayed width", () => {
    const { nav } = fakeNavigator();
    const elements = panelElements();
    new InvitePanel({ code: "BCDF", url: URL_ONE, nav, elements }).render();
    const perModule = Math.floor(Math.round(300 * devicePixelRatio) / 37);
    expect(elements.qrCanvas.width).toBe(37 * perModule);
  });

  it("refuses text past version 10", () => {
    expect(() => makeQr("x".repeat(300))).toThrow(/too long/);
  });
});

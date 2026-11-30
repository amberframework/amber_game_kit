// Invite (design 5.3): the join link and code, "Send invite" through the
// share sheet or "Copy link" through the clipboard, and a QR code of the link
// drawn on the phone screen for someone standing beside the player.
//
// The QR encoder is lifted from Quest/Saga web/js/qr.js (byte-identical in
// both): byte mode, error correction level M, versions 1 to 10 (up to 213
// bytes), ISO/IEC 18004. The paint step takes Woodshop's drawing options
// (fit to a width, quiet zone, dark and light colors).

// One alphabet for every game (Quest/Saga's; Woodshop's 19 letters are a subset).
export const CODE_LETTERS = "BCDFGHJKLMNPQRSTVWXZ";
export const CODE_LENGTH = 4;

// Upper-cases, drops anything outside the alphabet, keeps four letters.
export function sanitizeCode(text) {
  return String(text || "").toUpperCase().split("").filter((letter) => CODE_LETTERS.includes(letter)).join("").slice(0, CODE_LENGTH);
}

export function isWholeCode(code) {
  return sanitizeCode(code) === code && code.length === CODE_LENGTH;
}

// The code in ?join=CODE, or null.
export function joinCodeFromLocation(loc = location) {
  const code = sanitizeCode(new URLSearchParams(loc.search).get("join"));
  return code.length === CODE_LENGTH ? code : null;
}

// https://<host>/<game>/?join=CODE, from the page's own origin and base path.
export function joinUrl(code, { origin = location.origin, basePath = new URL(document.baseURI).pathname } = {}) {
  return `${origin}${basePath}?join=${code}`;
}

// The last code this phone played ("Continue"), under `<game>.last_code`.
export function rememberLastCode(game, code, storage = globalThis.localStorage) {
  try { storage.setItem(`${game}.last_code`, code); } catch { /* private mode */ }
}

export function lastCode(game, storage = globalThis.localStorage) {
  try { return sanitizeCode(storage.getItem(`${game}.last_code`)) || null; } catch { return null; }
}

// --- QR encoder (lifted) ---

// [ec codewords per block, blocks in group 1, data codewords each, blocks in group 2, data codewords each]
const BLOCKS_M = [null,
  [10, 1, 16, 0, 0], [16, 1, 28, 0, 0], [26, 1, 44, 0, 0], [18, 2, 32, 0, 0], [24, 2, 43, 0, 0],
  [16, 4, 27, 0, 0], [18, 4, 31, 0, 0], [22, 2, 38, 2, 39], [22, 3, 36, 2, 37], [26, 4, 43, 1, 44]];
const ALIGNMENT = [null, [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50]];

function gfMultiply(x, y) {
  let z = 0;
  for (let i = 7; i >= 0; i--) {
    z = (z << 1) ^ ((z >>> 7) * 0x11d);
    z ^= ((y >>> i) & 1) * x;
  }
  return z & 0xff;
}

function rsDivisor(degree) {
  const result = new Array(degree).fill(0);
  result[degree - 1] = 1;
  let root = 1;
  for (let k = 0; k < degree; k++) {
    for (let j = 0; j < result.length; j++) {
      result[j] = gfMultiply(result[j], root);
      if (j + 1 < result.length) result[j] ^= result[j + 1];
    }
    root = gfMultiply(root, 0x02);
  }
  return result;
}

function rsRemainder(data, divisor) {
  const result = divisor.map(() => 0);
  data.forEach((b) => {
    const factor = b ^ result.shift();
    result.push(0);
    divisor.forEach((coefficient, i) => { result[i] ^= gfMultiply(coefficient, factor); });
  });
  return result;
}

function dataCapacity(version) {
  const b = BLOCKS_M[version];
  return b[1] * b[2] + b[3] * b[4];
}

function encodeCodewords(bytes, version) {
  const bits = [];
  const push = (value, length) => { for (let i = length - 1; i >= 0; i--) bits.push((value >>> i) & 1); };
  push(4, 4);
  push(bytes.length, version < 10 ? 8 : 16);
  bytes.forEach((b) => push(b, 8));
  const capacityBits = dataCapacity(version) * 8;
  push(0, Math.min(4, capacityBits - bits.length));
  while (bits.length % 8) bits.push(0);
  const data = [];
  for (let i = 0; i < bits.length; i += 8) {
    let value = 0;
    for (let j = 0; j < 8; j++) value = (value << 1) | bits[i + j];
    data.push(value);
  }
  for (let pad = 0xec; data.length < dataCapacity(version); pad ^= 0xec ^ 0x11) data.push(pad);

  const spec = BLOCKS_M[version];
  const divisor = rsDivisor(spec[0]);
  const blocks = [];
  let offset = 0;
  for (let g = 0; g < 2; g++) {
    const count = spec[1 + g * 2];
    const size = spec[2 + g * 2];
    for (let n = 0; n < count; n++) {
      const block = data.slice(offset, offset + size);
      offset += size;
      blocks.push({ data: block, ec: rsRemainder(block, divisor) });
    }
  }
  const out = [];
  const longest = Math.max(...blocks.map((block) => block.data.length));
  for (let d = 0; d < longest; d++) blocks.forEach((block) => { if (d < block.data.length) out.push(block.data[d]); });
  for (let e = 0; e < spec[0]; e++) blocks.forEach((block) => { out.push(block.ec[e]); });
  return out;
}

function makeGrid(size) {
  return Array.from({ length: size }, () => new Array(size).fill(false));
}

function drawFormatBits(mask, modules, reserved) {
  const size = modules.length;
  const data = (0 << 3) | mask; // level M has format bits 00
  let rem = data;
  for (let i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >>> 9) * 0x537);
  const bits = ((data << 10) | rem) ^ 0x5412;
  const bit = (n) => ((bits >>> n) & 1) === 1;
  const set = (x, y, dark) => { modules[y][x] = dark; reserved[y][x] = true; };
  for (let a = 0; a <= 5; a++) set(8, a, bit(a));
  set(8, 7, bit(6));
  set(8, 8, bit(7));
  set(7, 8, bit(8));
  for (let b = 9; b < 15; b++) set(14 - b, 8, bit(b));
  for (let c = 0; c < 8; c++) set(size - 1 - c, 8, bit(c));
  for (let d = 8; d < 15; d++) set(8, size - 15 + d, bit(d));
  set(8, size - 8, true);
}

function drawFunctionPatterns(version, modules, reserved) {
  const size = modules.length;
  const set = (x, y, dark) => { modules[y][x] = dark; reserved[y][x] = true; };
  for (let i = 0; i < size; i++) { set(6, i, i % 2 === 0); set(i, 6, i % 2 === 0); }
  [[3, 3], [size - 4, 3], [3, size - 4]].forEach((center) => {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const x = center[0] + dx;
        const y = center[1] + dy;
        if (x < 0 || y < 0 || x >= size || y >= size) continue;
        const distance = Math.max(Math.abs(dx), Math.abs(dy));
        set(x, y, distance !== 2 && distance !== 4);
      }
    }
  });
  const positions = ALIGNMENT[version];
  positions.forEach((ay, i) => {
    positions.forEach((ax, j) => {
      const last = positions.length - 1;
      if ((i === 0 && j === 0) || (i === 0 && j === last) || (i === last && j === 0)) return;
      for (let dy = -2; dy <= 2; dy++) {
        for (let dx = -2; dx <= 2; dx++) set(ax + dx, ay + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1);
      }
    });
  });
  drawFormatBits(0, modules, reserved);
  if (version >= 7) {
    let rem = version;
    for (let k = 0; k < 12; k++) rem = (rem << 1) ^ ((rem >>> 11) * 0x1f25);
    const bits = (version << 12) | rem;
    for (let b = 0; b < 18; b++) {
      const isDark = ((bits >>> b) & 1) === 1;
      const a = size - 11 + (b % 3);
      const c = Math.floor(b / 3);
      set(a, c, isDark);
      set(c, a, isDark);
    }
  }
}

function drawCodewords(codewords, modules, reserved) {
  const size = modules.length;
  let i = 0;
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let vert = 0; vert < size; vert++) {
      for (let j = 0; j < 2; j++) {
        const x = right - j;
        const isUpward = ((right + 1) & 2) === 0;
        const y = isUpward ? size - 1 - vert : vert;
        if (!reserved[y][x] && i < codewords.length * 8) {
          modules[y][x] = ((codewords[i >>> 3] >>> (7 - (i & 7))) & 1) === 1;
          i++;
        }
      }
    }
  }
}

function maskHits(mask, x, y) {
  switch (mask) {
    case 0: return (x + y) % 2 === 0;
    case 1: return y % 2 === 0;
    case 2: return x % 3 === 0;
    case 3: return (x + y) % 3 === 0;
    case 4: return (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0;
    case 5: return ((x * y) % 2) + ((x * y) % 3) === 0;
    case 6: return (((x * y) % 2) + ((x * y) % 3)) % 2 === 0;
    default: return (((x + y) % 2) + ((x * y) % 3)) % 2 === 0;
  }
}

function applyMask(mask, modules, reserved) {
  const size = modules.length;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      if (!reserved[y][x] && maskHits(mask, x, y)) modules[y][x] = !modules[y][x];
    }
  }
}

// Rough readability score (lower is better): long runs, 2x2 blocks, imbalance.
function penalty(modules) {
  const size = modules.length;
  let score = 0;
  let dark = 0;
  for (let y = 0; y < size; y++) {
    let runRow = 1;
    let runColumn = 1;
    for (let x = 0; x < size; x++) {
      if (modules[y][x]) dark++;
      if (x > 0) {
        if (modules[y][x] === modules[y][x - 1]) { runRow++; if (runRow === 5) score += 3; else if (runRow > 5) score++; } else runRow = 1;
        if (modules[x][y] === modules[x - 1][y]) { runColumn++; if (runColumn === 5) score += 3; else if (runColumn > 5) score++; } else runColumn = 1;
      }
      if (x > 0 && y > 0) {
        const c = modules[y][x];
        if (c === modules[y][x - 1] && c === modules[y - 1][x] && c === modules[y - 1][x - 1]) score += 3;
      }
    }
  }
  score += Math.floor(Math.abs(dark * 20 - size * size * 10) / (size * size)) * 10;
  return score;
}

// A square grid of booleans (true = dark) for `text`.
export function makeQr(text) {
  const bytes = Array.from(new TextEncoder().encode(text));
  let version = 1;
  while (version <= 10 && dataCapacity(version) < bytes.length + (version < 10 ? 2 : 3)) version++;
  if (version > 10) throw new Error("text too long for this QR encoder");
  const size = version * 4 + 17;
  const codewords = encodeCodewords(bytes, version);
  let best = null;
  let bestScore = Infinity;
  for (let mask = 0; mask < 8; mask++) {
    const modules = makeGrid(size);
    const reserved = makeGrid(size);
    drawFunctionPatterns(version, modules, reserved);
    drawCodewords(codewords, modules, reserved);
    applyMask(mask, modules, reserved);
    drawFormatBits(mask, modules, reserved);
    const score = penalty(modules);
    if (score < bestScore) { bestScore = score; best = modules; }
  }
  return best;
}

// Paints `text` as a QR code on a canvas. Options: widthPx (fit the code,
// quiet zone included, into this many device pixels; whole pixels per
// module), or pixelsPerModule; quietZone in modules (default 4); dark, light.
// Answers { modules, pixelsPerModule }.
export function paintQr(canvas, text, { widthPx = null, pixelsPerModule = 4, quietZone = 4, dark = "#000000", light = "#ffffff" } = {}) {
  const modules = makeQr(text);
  const size = modules.length;
  const span = size + quietZone * 2;
  const perModule = widthPx ? Math.max(1, Math.floor(widthPx / span)) : pixelsPerModule;
  const total = span * perModule;
  canvas.width = total;
  canvas.height = total;
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = light;
  ctx.fillRect(0, 0, total, total);
  ctx.fillStyle = dark;
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      if (modules[y][x]) ctx.fillRect((x + quietZone) * perModule, (y + quietZone) * perModule, perModule, perModule);
    }
  }
  return { modules, pixelsPerModule: perModule };
}

// --- The panel ---

// Every game page's Invite panel (phone and TV). elements: { codeLabel,
// linkLabel, sendButton, qrCanvas } (any may be missing); nav: navigator.
export class InvitePanel {
  constructor({ code, url = joinUrl(code), title = document.title, text = "Join my game", elements = {}, nav = navigator, colors = {} }) {
    this.code = code;
    this.url = url;
    this.title = title;
    this.text = text;
    this.elements = elements;
    this.nav = nav;
    this.colors = colors;
    this.hasFailedCopyOnce = false;
  }

  canShare() {
    if (typeof this.nav.share !== "function") return false;
    if (typeof this.nav.canShare === "function") return this.nav.canShare({ url: this.url }) !== false;
    return true;
  }

  sendLabel() { return this.canShare() ? "Send invite" : "Copy link"; }

  // Fills the panel: code in large letters, the link, the send button's
  // label, and the QR sized to the canvas's displayed width.
  render() {
    const { codeLabel, linkLabel, sendButton, qrCanvas } = this.elements;
    if (codeLabel) codeLabel.textContent = this.code;
    if (linkLabel) linkLabel.textContent = this.url;
    if (sendButton) sendButton.textContent = this.sendLabel();
    if (qrCanvas) {
      const displayedWidth = qrCanvas.getBoundingClientRect().width || qrCanvas.width || 256;
      paintQr(qrCanvas, this.url, { widthPx: Math.round(displayedWidth * (globalThis.devicePixelRatio || 1)), ...this.colors });
    }
  }

  // Runs inside the send button's own tap handler. Answers "shared",
  // "dismissed", "copied" or "copy_failed" (the link text is then selected so
  // the player can copy it by hand; the next tap tries the clipboard again).
  async send() {
    if (this.canShare()) {
      try {
        await this.nav.share({ title: this.title, text: this.text, url: this.url });
        return "shared";
      } catch (error) {
        if (error && error.name === "AbortError") return "dismissed";
      }
    }
    try {
      await this.nav.clipboard.writeText(this.url);
      return "copied";
    } catch {
      this.hasFailedCopyOnce = true;
      this.selectLinkText();
      return "copy_failed";
    }
  }

  selectLinkText() {
    const { linkLabel } = this.elements;
    if (!linkLabel || typeof getSelection !== "function") return;
    const range = document.createRange();
    range.selectNodeContents(linkLabel);
    const selection = getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
  }
}

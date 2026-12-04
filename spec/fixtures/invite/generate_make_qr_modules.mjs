// Writes make_qr_modules.json beside this script: the page's own makeQr
// (web/kit/invite.js) run under node for each text below, so the Crystal
// port (AmberGameKit::Invite::MakeQrModules) can be checked module for module.
//
//   node spec/fixtures/invite/generate_make_qr_modules.mjs
//
// Each row is a string of "1" (dark) and "0" (light). The mask is read back
// from the symbol's own format bits (level M, so the top two bits are 00).
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { makeQr } from "../../../web/kit/invite.js";

const here = dirname(fileURLToPath(import.meta.url));
const rally = "https://agentc.consulting/rally/?join=";
const listOfCodes = ["BCDF", "GHJK", "LMNP", "QRST", "VWXZ", "ZXWV", "TSRQ", "PNML", "KJHG", "FDCB", "MQXB"];
const listOfTexts = [
  ...listOfCodes.map((code) => `${rally}${code}`),
  "https://agentc.consulting:8443/rally/?join=XZQW",
  "https://agentc.consulting/rally/?join=BCDF&player=7f3a9c2e-41d8-4b6e-9a0f",
  "https://agentc.consulting/rally/?join=BCDF&player=7f3a9c2e-41d8-4b6e-9a0f-1c2d3e4f5a6b&seat=2&world=pocket-rally-season-one-track-04",
  `https://agentc.consulting/rally/?join=BCDF&note=${"a".repeat(160)}`,
  // Wider coverage so every penalty rule decides some mask: 40 more codes
  // stepped through the alphabet, and texts of every 9th length up to 213
  // bytes (versions 1 to 10).
  ...Array.from({ length: 40 }, (_, n) => {
    const letter = (k) => "BCDFGHJKLMNPQRSTVWXZ"[(n * 7 + k * 13 + n * k) % 20];
    return `${rally}${letter(0)}${letter(1)}${letter(2)}${letter(3)}`;
  }),
  ...Array.from({ length: 24 }, (_, n) => "Pocket Rally invite ".repeat(11).slice(0, 1 + n * 9) + (n === 23 ? "x".repeat(5) : "")),
];

function maskFromFormatBits(modules) {
  let bits = 0;
  for (let b = 10; b < 15; b++) bits |= (modules[8][14 - b] ? 1 : 0) << b;
  return ((bits ^ 0x5412) >>> 10) & 7;
}

const listOfSymbols = listOfTexts.map((text) => {
  const modules = makeQr(text);
  return {
    text,
    version: (modules.length - 17) / 4,
    mask: maskFromFormatBits(modules),
    list_of_rows: modules.map((row) => row.map((isDark) => (isDark ? "1" : "0")).join("")),
  };
});

const fixture = {
  regenerate_with: "node spec/fixtures/invite/generate_make_qr_modules.mjs",
  source: "web/kit/invite.js makeQr",
  list_of_symbols: listOfSymbols,
};
writeFileSync(join(here, "make_qr_modules.json"), `${JSON.stringify(fixture, null, 1)}\n`);
listOfSymbols.forEach((symbol) => console.log(`v${symbol.version} mask ${symbol.mask} ${symbol.text.length} bytes ${symbol.text}`));

import { renderToStaticMarkup } from "react-dom/server";
import { readFileSync, writeFileSync } from "node:fs";
import { test } from "bun:test";
import { Glob } from "bun";
import { chromium } from "playwright";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { WorkingCountsContext } from "../src/agent-session/acpmux/conversation/workingForModel";
import { LiveLineTokensContext, type LiveLineTokens } from "../src/agent-session/acpmux/conversation/liveLineTokens";
const START = Date.UTC(2026, 10, 29, 9, 0, 0);
const counts = { tokens: 47_400, split: { output: 47_400, input: 1_200, cacheRead: 2_600_000, cacheWrite: 98_800 } };
const css = [...new Glob("src/{ui,styles,agent-session/acpmux/conversation}/**/*.css").scanSync(".")]
  .map((p) => readFileSync(p, "utf8").replace(/@import[^;]*;/g, "")).join("\n");
const row = (look: LiveLineTokens, label: string) => `<div class="shot"><div class="cap">${label}</div>` +
  renderToStaticMarkup(<LiveLineTokensContext.Provider value={look}><WorkingCountsContext.Provider value={counts}>
    <Thinking since={START} now={() => START + 182_000} below turnTotal /></WorkingCountsContext.Provider></LiveLineTokensContext.Provider>) + "</div>";
for (const [name, look, label] of [["before", "off", "Before (Off, the default)"], ["after-total", "total", "After: One count (claude-code look)"], ["after-split", "split", "After: Out and in"]] as const) {
  const html = `<!doctype html><html><head><meta charset="utf-8"><style>${css}
  body{margin:0;padding:16px 20px;background:#1e1e1e;color:#ddd;font:13px -apple-system,system-ui,sans-serif;width:520px}
  .cap{font-size:11px;color:#888;margin-bottom:6px}</style></head><body>${row(look, label)}</body></html>`;
  writeFileSync(`/tmp/llt-shots/${name}.html`, html);
}
test("shots", async () => {
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 560, height: 90 }, deviceScaleFactor: 2 });
for (const name of ["before", "after-total", "after-split"]) {
  await page.goto(`file:///tmp/llt-shots/${name}.html`);
  await page.screenshot({ path: `/tmp/llt-shots/${name}.png` });
}
await browser.close();
}, 120_000);

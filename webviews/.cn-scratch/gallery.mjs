// Scratch (not committed): shots of the composer hat and the New Tab card, dark theme, at 320/380/430/600 px and
// 1x/1.5x, from a running gallery dev server, into OUT/<label>/; then, with --sheet, lays the before and after
// shots out as one dark sheet per surface and scale.
//   bun gallery.mjs shoot OUT LABEL PORT     bun gallery.mjs sheet OUT
import fs from "node:fs";
import path from "node:path";
import { chromium } from "playwright";
const [mode, outArg, label, port = "5791"] = process.argv.slice(2);
const out = path.resolve(outArg);
const WIDTHS = [320, 380, 430, 600];
const SCALES = [1, 1.5];
const SURFACES = [
  { name: "hat", title: "Chat composer hat", entry: "agent-pane.composer-hat-crown", entryPath: "src/agent-session/acpmux/subagents/ComposerHatCrown.gallery.ts", variant: "long-run-closed", clip: [".acpmux-running-tray", ".acpmux-composer"], height: 460 },
  { name: "newtab", title: "New Tab composer", entry: "agent-pane.new-tab", entryPath: "src/agent-session/acpmux/newtab/NewTabScreen.gallery.ts", variant: "reasoning-chip", clip: [".nt-composer"], height: 640 },
];
const browser = await chromium.launch({ headless: true, ...(process.env.CMUX_CHROME_HEADLESS_SHELL ? { executablePath: process.env.CMUX_CHROME_HEADLESS_SHELL } : {}) });
if (mode === "shoot") {
  const dir = path.join(out, label);
  fs.mkdirSync(dir, { recursive: true });
  for (const s of SURFACES) for (const scale of SCALES) for (const width of WIDTHS) {
    const ctx = await browser.newContext({ viewport: { width, height: s.height }, deviceScaleFactor: 2, colorScheme: "dark" });
    const page = await ctx.newPage();
    const q = new URLSearchParams({ entry: s.entry, entryPath: s.entryPath, variant: s.variant, colorScheme: "dark", frame: "component" });
    await page.goto(`http://127.0.0.1:${port}/gallery/frame.html?${q}`);
    for (;;) { try { await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 120000 }); break; } catch (e) { if (!/context was destroyed|navigat/i.test(String(e))) throw e; } }
    if (scale !== 1) await page.evaluate((zoom) => {
      const r = document.documentElement.style;
      for (const key of ["composer-zoom", "density-scale", "density-text-scale"]) r.setProperty("--cmux-" + key, String(zoom));
      r.setProperty("--cmux-interface-scale", String(Math.max(1, zoom)));
      r.setProperty("--cmux-row-text-scale", String(zoom));
      r.setProperty("--cmux-row-icon-scale", String(Math.round(16.5 * zoom * 2) / 2 / 16.5));
      window.dispatchEvent(new Event("cmux-ui-scale-change"));
    }, scale);
    await page.waitForTimeout(700);
    const box = await page.evaluate((sels) => {
      const rs = sels.flatMap((s) => [...document.querySelectorAll(s)].slice(0, 1)).map((e) => e.getBoundingClientRect());
      if (!rs.length) return null;
      const x = Math.min(...rs.map((r) => r.left)), y = Math.min(...rs.map((r) => r.top));
      return { x, y, w: Math.max(...rs.map((r) => r.right)) - x, h: Math.max(...rs.map((r) => r.bottom)) - y };
    }, s.clip);
    const m = 12;
    const clip = box ? { x: 0, y: Math.max(0, box.y - m), width, height: Math.min(s.height - Math.max(0, box.y - m), box.h + 2 * m) } : undefined;
    const file = path.join(dir, `${s.name}-${width}-x${scale}.png`);
    await page.screenshot({ path: file, clip });
    console.log(file);
    await ctx.close();
  }
} else {
  const sheets = path.join(out, "sheets");
  fs.mkdirSync(sheets, { recursive: true });
  const img = (file) => fs.existsSync(file) ? `data:image/png;base64,${fs.readFileSync(file).toString("base64")}` : "";
  for (const s of SURFACES) for (const scale of SCALES) {
    const rows = ["before", "after"].map((which) => `<tr><th>${which === "before" ? "Before (feat-cmux-next)" : "After (this PR)"}</th>${WIDTHS.map((w) => `<td><img style="width:${w}px" src="${img(path.join(out, which, `${s.name}-${w}-x${scale}.png`))}"></td>`).join("")}</tr>`).join("");
    const html = `<!doctype html><html><body style="margin:0;background:#111;color:#ddd;font:14px -apple-system,system-ui,sans-serif;padding:16px">
<h2 style="margin:0 0 12px;font-weight:600">${s.title}, dark theme, ${scale === 1 ? "Default size" : "1.5x composer size"}</h2>
<table style="border-spacing:16px 10px"><tr><th></th>${WIDTHS.map((w) => `<th style="text-align:left">${w} px</th>`).join("")}</tr>${rows}</table></body></html>`;
    const page = await browser.newPage({ viewport: { width: 1900, height: 400 }, deviceScaleFactor: 2 });
    await page.setContent(html);
    await page.waitForTimeout(200);
    const file = path.join(sheets, `${s.name}-x${scale}.png`);
    await page.screenshot({ path: file, fullPage: true });
    console.log(file);
    await page.close();
  }
}
await browser.close();

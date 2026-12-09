// Scratch: dark-theme shots of the composer hat and the New Tab card at narrow widths.
// bun .cn-scratch/shoot.mjs OUT_DIR [port]
import fs from "node:fs";
import path from "node:path";
import { chromium } from "playwright";
const out = path.resolve(process.argv[2]);
const port = process.argv[3] ?? "5791";
fs.mkdirSync(out, { recursive: true });
const WIDTHS = [320, 380, 430, 600];
const SURFACES = JSON.parse(process.env.SURFACES ?? "null") ?? [
  { name: "hat", entry: "agent-pane.composer-hat-crown", entryPath: "src/agent-session/acpmux/subagents/ComposerHatCrown.gallery.ts", variant: process.env.HAT_VARIANT ?? "mixed-closed", clip: [".acpmux-running-tray", ".acpmux-composer"], height: 420 },
  { name: "newtab", entry: "agent-pane.new-tab", entryPath: "src/agent-session/acpmux/newtab/NewTabScreen.gallery.ts", variant: process.env.NT_VARIANT ?? "current-composer", clip: [".nt-composer"], height: 640 },
];
const browser = await chromium.launch({ headless: true });
for (const s of SURFACES) for (const width of WIDTHS) {
  const ctx = await browser.newContext({ viewport: { width, height: s.height }, deviceScaleFactor: 2, colorScheme: "dark" });
  const page = await ctx.newPage();
  const q = new URLSearchParams({ entry: s.entry, entryPath: s.entryPath, variant: s.variant, colorScheme: "dark", frame: "component" });
  await page.goto(`http://127.0.0.1:${port}/gallery/frame.html?${q}`);
  for (;;) { try { await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 60000 }); break; } catch (e) { if (!/context was destroyed|navigat/i.test(String(e))) throw e; } }
  const scale = Number(process.env.SCALE ?? 1);
  if (scale !== 1) await page.evaluate((scale) => {
    const r = document.documentElement.style;
    for (const key of ["composer-zoom", "density-scale", "density-text-scale"]) r.setProperty("--cmux-" + key, String(scale));
    r.setProperty("--cmux-interface-scale", String(Math.max(1, scale)));
    r.setProperty("--cmux-row-text-scale", String(scale));
    r.setProperty("--cmux-row-icon-scale", String(Math.round(16.5 * scale * 2) / 2 / 16.5));
    window.dispatchEvent(new Event("cmux-ui-scale-change"));
  }, scale);
  await page.waitForTimeout(600);
  const box = await page.evaluate((sels) => {
    const rs = sels.flatMap((s) => [...document.querySelectorAll(s)].slice(0, 1)).map((e) => e.getBoundingClientRect());
    if (!rs.length) return null;
    const x = Math.min(...rs.map((r) => r.left)), y = Math.min(...rs.map((r) => r.top));
    return { x, y, w: Math.max(...rs.map((r) => r.right)) - x, h: Math.max(...rs.map((r) => r.bottom)) - y };
  }, s.clip);
  const m = 16;
  const clip = box ? { x: Math.max(0, box.x - m), y: Math.max(0, box.y - m), width: Math.min(width - Math.max(0, box.x - m), box.w + 2 * m), height: box.h + 2 * m } : undefined;
  const file = path.join(out, `${s.name}-${width}.png`);
  await page.screenshot({ path: file, clip });
  console.log(file, JSON.stringify(box));
  await ctx.close();
}
await browser.close();

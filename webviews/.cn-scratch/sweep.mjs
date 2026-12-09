// Scratch sweep: ink overlap report per surface x width x scale.
import fs from "node:fs";
import { chromium } from "playwright";
const port = process.argv[2] ?? "5791";
const ink = fs.readFileSync(new URL("./ink.js", import.meta.url), "utf8");
const SURF = {
  hat: { entry: "agent-pane.composer-hat-crown", entryPath: "src/agent-session/acpmux/subagents/ComposerHatCrown.gallery.ts", variant: process.env.HAT_VARIANT ?? "long-run-closed", card: ".acpmux-running-tray", scope: ".acpmux-crown__bar", height: 420 },
  newtab: { entry: "agent-pane.new-tab", entryPath: "src/agent-session/acpmux/newtab/NewTabScreen.gallery.ts", variant: process.env.NT_VARIANT ?? "reasoning-chip", card: ".nt-box", scope: null, height: 640 },
};
const which = (process.env.ONLY ?? "hat,newtab").split(",");
const widths = (process.env.WIDTHS ?? "260,280,300,320,340,360,380,400,430,460,500,600").split(",").map(Number);
const scales = (process.env.SCALES ?? "1,1.25,1.5").split(",").map(Number);
const browser = await chromium.launch({ headless: true });
for (const name of which) {
  const s = SURF[name];
  for (const scale of scales) for (const width of widths) {
    const ctx = await browser.newContext({ viewport: { width, height: s.height }, deviceScaleFactor: 1, colorScheme: "dark" });
    const page = await ctx.newPage();
    const q = new URLSearchParams({ entry: s.entry, entryPath: s.entryPath, variant: s.variant, colorScheme: "dark", frame: "component" });
    await page.goto(`http://127.0.0.1:${port}/gallery/frame.html?${q}`);
    for (;;) { try { await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 60000 }); break; } catch (e) { if (!/context was destroyed|navigat/i.test(String(e))) throw e; } }
    if (scale !== 1) await page.evaluate((scale) => {
      const r = document.documentElement.style;
      for (const key of ["composer-zoom", "density-scale", "density-text-scale"]) r.setProperty("--cmux-" + key, String(scale));
      r.setProperty("--cmux-interface-scale", String(Math.max(1, scale)));
      r.setProperty("--cmux-row-text-scale", String(scale));
      r.setProperty("--cmux-row-icon-scale", String(Math.round(16.5 * scale * 2) / 2 / 16.5));
      window.dispatchEvent(new Event("cmux-ui-scale-change"));
    }, scale);
    await page.waitForTimeout(400);
    await page.addScriptTag({ content: ink });
    const res = await page.evaluate(([c, sc]) => window.__inkCheck(c, sc), [s.card, s.scope]);
    console.log(`${name} w=${width} x${scale}: ${res.error ?? (res.problems.length ? res.problems.slice(0, 4).join(" | ") : "ok")} (inks ${res.inks})`);
    await ctx.close();
  }
}
await browser.close();

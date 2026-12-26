// Sweep the pane 520->300->520 px in bar and plain footers; per frame, report fit labels whose ::before draws beside the full form.
// Run: cd webviews && node scripts/measure/model-chip-resize-frames.mjs $PWD
import { createServer } from "vite";
import path from "node:path";
import { chromium } from "playwright";
const w = process.argv[2];
const vite = await createServer({
  configFile: path.join(w, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1" },
  logLevel: "error",
});
await vite.listen();
const { port } = vite.httpServer.address();
const b = await chromium.launch({ channel: "chrome" });
for (const motion of ["no-preference", "reduce"])
  for (const plain of [false, true]) {
    const p = await b.newPage({ viewport: { width: 520, height: 700 }, reducedMotion: motion });
    await p.goto(`http://127.0.0.1:${port}/?mock`);
    await p.waitForSelector('button[data-menu="Model"]', { timeout: 240000, state: "attached" });
    if (plain) await p.evaluate(() => window.cmuxAcpmuxComposer?.({ plainFooter: true }));
    await p.waitForTimeout(800);
    await p.evaluate(() => {
      window.__bad = [];
      window.__n = 0;
      const tick = () => {
        window.__n++;
        for (const btn of document.querySelectorAll('button[data-menu="Model"]')) {
          const drawn = {};
          for (const el of btn.querySelectorAll("[data-fit-part]")) {
            const s = getComputedStyle(el);
            const isLabel = el.classList.contains("acpmux-fit-label");
            const v = isLabel ? getComputedStyle(el, "::before").visibility : s.visibility;
            if (v === "visible" && s.display !== "none")
              (drawn[el.dataset.fitPart] ??= []).push(
                (el.dataset.label || el.textContent) + (isLabel && s.visibility !== "visible" ? "(pseudo-only)" : ""),
              );
          }
          if (Object.values(drawn).some((x) => x.length > 1)) window.__bad.push(JSON.stringify(drawn));
        }
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
    });
    for (let i = 0; i < 3; i++)
      for (let width = 520; width >= 300; width -= 4) {
        await p.setViewportSize({ width, height: 700 });
      }
    for (let width = 300; width <= 520; width += 4) await p.setViewportSize({ width, height: 700 });
    await p.waitForTimeout(300);
    const r = await p.evaluate(() => ({
      n: window.__n,
      bad: window.__bad.length,
      kinds: [...new Set(window.__bad)].slice(0, 5),
    }));
    console.log(motion, plain ? "plain" : "bar", JSON.stringify(r));
    await p.close();
  }
await b.close();
await vite.close();

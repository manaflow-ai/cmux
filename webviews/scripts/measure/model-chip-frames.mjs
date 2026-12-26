// Sample the model chip every animation frame from the first paint; report frames where two forms of one part draw.
// Run: cd webviews && node scripts/measure/model-chip-frames.mjs $PWD '[{"q":"","w":470}]'
import { createServer } from "vite";
import path from "node:path";
import { chromium } from "playwright";
const webviews = process.argv[2];
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1" },
  logLevel: "error",
});
await vite.listen();
const { port } = vite.httpServer.address();
const browser = await chromium.launch({ headless: true, channel: "chrome" });
const sampler = () => {
  const frames = [];
  window.__mpoFrames = frames;
  const t0 = performance.now();
  const vis = (el) => {
    const s = getComputedStyle(el);
    const r = el.getBoundingClientRect();
    return s.visibility === "visible" && s.display !== "none" && r.width > 0.5 && s.opacity !== "0";
  };
  const label = (el) => el.getAttribute("data-label") || el.textContent.trim();
  const tick = () => {
    const chips = [...document.querySelectorAll('button[data-menu="Model"]')];
    const out = chips.map((chip) => {
      const parts = {};
      for (const el of chip.querySelectorAll("[data-fit-part], .acpmux-model-name, .acpmux-model-detail")) {
        if (!vis(el)) continue;
        // a part hidden by an ancestor
        let hidden = false;
        for (let p = el.parentElement; p && p !== chip; p = p.parentElement) if (!vis(p)) hidden = true;
        if (hidden) continue;
        const kind =
          el.getAttribute("data-fit-part") || (el.classList.contains("acpmux-model-name") ? "model" : "detail");
        (parts[kind] ??= []).push(label(el));
      }
      return { text: chip.innerText.replace(/\s+/g, " ").trim(), parts, visible: vis(chip) };
    });
    if (out.length || frames.length)
      frames.push({
        t: Math.round(performance.now() - t0),
        chips: out,
        n: document.querySelectorAll(".acpmux-composer-bar").length,
      });
    if (frames.length < 4000) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
};
const results = [];
const cases = JSON.parse(process.argv[3] ?? "null") ?? [
  { q: "mock", w: 470 },
  { q: "mock", w: 400 },
  { q: "mock&slowDaemon&slowMethod=session/new&slowMs=2000", w: 470 },
  { q: "mock&slowDaemon&slowMethod=initialize&slowMs=2000", w: 470 },
  { q: "mock&slowDaemon&slowMethod=session/new&slowMs=2000", w: 400 },
];
for (const c of cases)
  for (const motion of ["no-preference", "reduce"]) {
    const page = await browser.newPage({ viewport: { width: c.w, height: 700 }, reducedMotion: motion });
    await page.addInitScript(sampler);
    await page.goto(`http://127.0.0.1:${port}/?${c.q}`);
    await page.waitForSelector('button[data-menu="Model"]', { timeout: 90000 });
    await page.waitForTimeout(c.wait ?? 5000);
    const frames = await page.evaluate(() => window.__mpoFrames);
    const bad = frames.filter((f) =>
      f.chips.some((ch) => ch.visible && Object.values(ch.parts).some((v) => v.length > 1)),
    );
    const texts = [
      ...new Set(frames.flatMap((f) => f.chips.filter((ch) => ch.visible).map((ch) => JSON.stringify(ch.parts)))),
    ];
    results.push({ ...c, motion, frames: frames.length, bad: bad.length, firstBad: bad[0], seq: texts.slice(0, 8) });
    await page.close();
  }
console.log(JSON.stringify(results, null, 1));
await browser.close();
await vite.close();

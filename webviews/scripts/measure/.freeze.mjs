import { createServer } from "vite"; import path from "node:path"; import { chromium } from "playwright";
const w = process.argv[2]; const outDir = process.argv[3];
const vite = await createServer({ configFile: path.join(w, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen(); const { port } = vite.httpServer.address();
const b = await chromium.launch();
for (const motion of ["no-preference", "reduce"]) {
  const p = await b.newPage({ viewport: { width: 520, height: 700 }, reducedMotion: motion, deviceScaleFactor: 2 });
  await p.goto(`http://127.0.0.1:${port}/?mock`);
  await p.waitForSelector('button[data-menu="Model"] .acpmux-fit-label', { timeout: 240000, state: "attached" });
  await p.waitForTimeout(1000);
  const cdp = await p.context().newCDPSession(p); await cdp.send("Animation.enable");
  const btn = p.locator('button[data-menu="Model"]').first();
  // Narrow form first (as a row that was narrow at load), then freeze time and widen: frame 0 of the swap.
  await p.evaluate(() => { const bar = document.querySelector('button[data-menu="Model"]').closest(".acpmux-composer-bar"); window.__bar = bar; bar.setAttribute("data-fit-model", "family"); bar.setAttribute("data-fit-effort", "short"); });
  await p.waitForTimeout(200);
  await cdp.send("Animation.setPlaybackRate", { playbackRate: 0 });
  const anim = await p.evaluate(() => { const bar = window.__bar; bar.removeAttribute("data-fit-model"); bar.removeAttribute("data-fit-effort"); getComputedStyle(bar).width;
    const btn = bar.querySelector('button[data-menu="Model"]');
    return { anims: document.getAnimations().filter((a) => btn.contains(a.effect?.target)).map((a) => `${a.constructor.name} ${a.effect.pseudoElement ?? ""} ${a.transitionProperty ?? a.animationName} ${a.effect.target.dataset.label ?? ""}`),
      labelBefore: [...btn.querySelectorAll(".acpmux-fit-label")].map((el) => `${el.dataset.label}:${getComputedStyle(el, "::before").visibility}`) }; });
  await btn.screenshot({ path: `${outDir}/frame0-${motion}.png`, animations: "allow" });
  console.log(motion, JSON.stringify(anim));
  await cdp.send("Animation.setPlaybackRate", { playbackRate: 1 });
  await p.close();
}
await b.close(); await vite.close();

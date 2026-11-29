import { createServer } from "vite"; import path from "node:path"; import { chromium } from "playwright";
const w = process.argv[2];
const vite = await createServer({ configFile: path.join(w, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen(); const { port } = vite.httpServer.address();
const b = await chromium.launch();
for (const motion of ["no-preference", "reduce"]) {
  const p = await b.newPage({ viewport: { width: 520, height: 700 }, reducedMotion: motion });
  await p.goto(`http://127.0.0.1:${port}/?mock`);
  await p.waitForSelector('button[data-menu="Model"] .acpmux-fit-label', { timeout: 240000, state: "attached" });
  await p.waitForTimeout(800);
  const r = await p.evaluate(async () => {
    const raf = () => new Promise((r) => requestAnimationFrame(() => r()));
    const btn = document.querySelector('button[data-menu="Model"]'); const bar = btn.closest(".acpmux-composer-bar");
    const read = () => [...btn.querySelectorAll("[data-fit-part]")].map((el) => {
      const lab = el.classList.contains("acpmux-fit-label");
      const pe = lab ? getComputedStyle(el, "::before") : getComputedStyle(el);
      return `${el.dataset.label || el.textContent}:${pe.visibility}${lab ? `(td ${pe.transitionDuration})` : ""}`;
    });
    const out = {};
    bar.setAttribute("data-fit-model", "family"); bar.setAttribute("data-fit-effort", "short"); await raf(); await raf();
    out.narrow = read();
    bar.removeAttribute("data-fit-model"); bar.removeAttribute("data-fit-effort");
    out.wideSameFrame = read();
    await raf(); out.wideNextFrame = read();
    return out;
  });
  console.log(motion, JSON.stringify(r));
  await p.close();
}
await b.close(); await vite.close();

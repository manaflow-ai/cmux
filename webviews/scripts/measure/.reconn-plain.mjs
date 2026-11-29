import { createServer } from "vite"; import path from "node:path"; import { chromium } from "playwright";
const w = process.argv[2];
const vite = await createServer({ configFile: path.join(w, "vite.config.acpmux-pane.mjs"), server: { port: 0, host: "127.0.0.1" }, logLevel: "error" });
await vite.listen(); const { port } = vite.httpServer.address();
const b = await chromium.launch();
for (const motion of ["no-preference", "reduce"]) for (const slow of ["initialize", "session/load"]) for (const width of [520, 470, 440, 400]) {
  const p = await b.newPage({ viewport: { width, height: 700 }, reducedMotion: motion });
  await p.goto(`http://127.0.0.1:${port}/?mock`);
  await p.waitForSelector('button[data-menu="Model"]', { timeout: 240000, state: "attached" });
  await p.evaluate(() => window.cmuxAcpmuxComposer?.({ plainFooter: true }));
  await p.waitForSelector('.acpmux-composer-foot[data-footer-look="plain"]', { timeout: 30000 });
  await p.waitForTimeout(800);
  const r = await p.evaluate(async (slow) => {
    const { MockAcpmuxSocket } = await import(/* @vite-ignore */ "/mock.ts");
    const frames = []; let stop = false;
    const tick = () => {
      const chips = [...document.querySelectorAll('button[data-menu="Model"]')].map((btn) => {
        const drawn = {};
        for (const el of btn.querySelectorAll("[data-fit-part], .acpmux-model-name, .acpmux-model-detail")) {
          const s = getComputedStyle(el); const lab = el.classList.contains("acpmux-fit-label");
          const v = lab ? getComputedStyle(el, "::before").visibility : s.visibility;
          if (v === "visible" && s.display !== "none" && el.getBoundingClientRect().width > 0.5) (drawn[el.dataset.fitPart || (el.classList.contains("acpmux-model-name") ? "model" : "detail")] ??= []).push(el.dataset.label || el.textContent);
        }
        return JSON.stringify(drawn);
      });
      frames.push(chips.join(" | ") + ` #${chips.length}`);
      if (!stop) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
    if (slow !== "none") { globalThis.cmuxAcpmuxMockSlowMethod = slow; globalThis.cmuxAcpmuxMockSlowMs = 1500; }
    const live = MockAcpmuxSocket.live; live.close(); live.onclose?.();
    await new Promise((r) => setTimeout(r, 5000)); stop = true;
    const seq = []; for (const f of frames) if (seq.at(-1)?.f !== f) seq.push({ f, n: 1 }); else seq.at(-1).n++;
    const bad = frames.filter((f) => /\["[^"]*","/.test(f)).length;
    return { frames: frames.length, bad, seq: seq.map((s) => `${s.n}x ${s.f}`).slice(0, 6) };
  }, slow);
  console.log(motion, slow, width, JSON.stringify(r));
  await p.close();
}
await b.close(); await vite.close();

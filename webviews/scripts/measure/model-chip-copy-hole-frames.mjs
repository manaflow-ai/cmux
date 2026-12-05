// Double-label probe for a chat loading under its copy (chatSnapshot/paint.ts) with the live composer
// showing through the copy's hole (chatSnapshot/liveComposer.ts): over a few frames, which of the live
// root's model and effort labels outside the hole still draw. The copy paints no background, so each
// one draws under the copy's own label at the same spot (Leo, 2026-11-29: "this happens a lot on loading
// chat pages. it happened on restaring to update same").
// node scripts/measure/model-chip-copy-hole-frames.mjs WEBVIEWS OUT.json
import path from "node:path";
import { writeFileSync } from "node:fs";
import { createServer } from "vite";
import { chromium } from "playwright";

const w = process.argv[2];
const vite = await createServer({
  configFile: path.join(w, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1" },
  logLevel: "error",
});
await vite.listen();
const { port } = vite.httpServer.address();
const browser = await chromium.launch();

/// In the page: the copy over the live root, the hole opened by the real fitLiveComposer, then the
/// drawn labels of the live root outside the box, frame by frame.
const holeFrames = async ({ fitEffort, frames, mod }) => {
  const { fitLiveComposer, undoLiveComposer } = await import(mod);
  const root = document.getElementById("root");
  const box = root.querySelector(".acpmux-composer .acpmux-composer-box");
  if (!box) return { error: "no live box" };
  const foot = root.querySelector(".acpmux-composer-foot");
  if (fitEffort && foot) foot.dataset.fitEffort = fitEffort;
  // The copy, as paint.ts draws it: a fixed host over the page with the composer as it was.
  const host = document.createElement("cmux-chat-snapshot");
  host.style.cssText = "position:fixed;inset:0;display:block;pointer-events:none";
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = root.querySelector(".acpmux-composer").outerHTML;
  const copy = shadow.querySelector(".acpmux-composer-box");
  // Unstyled in this probe: it stands where the live box is, as the real copy does.
  copy.getBoundingClientRect = () => box.getBoundingClientRect();
  document.body.appendChild(host);
  root.style.opacity = "0";
  const opened = fitLiveComposer(document);
  const drawn = (el, pseudo) => {
    const own = getComputedStyle(el, pseudo);
    if (own.visibility !== "visible") return false;
    for (let at = el; at; at = at.parentElement) {
      const s = getComputedStyle(at);
      if (s.display === "none" || s.opacity === "0") return false;
    }
    return el.getClientRects().length > 0;
  };
  const out = [];
  for (let i = 0; i < frames; i++) {
    await new Promise((r) => requestAnimationFrame(r));
    const leaks = [];
    for (const el of root.querySelectorAll('[data-menu="Model"] span, [data-menu="Model"] [data-label]')) {
      if (box.contains(el)) continue;
      const fit = el.hasAttribute("data-label");
      const text = fit
        ? el.getAttribute("data-label")
        : [...el.childNodes]
            .filter((n) => n.nodeType === 3)
            .map((n) => n.textContent)
            .join("")
            .trim();
      if (text && drawn(el, fit ? "::before" : null)) leaks.push(text);
    }
    out.push(leaks);
  }
  undoLiveComposer();
  host.remove();
  root.style.removeProperty("opacity");
  return { opened, frames: out };
};

const results = [];
for (const motion of ["no-preference", "reduce"])
  for (const width of [520, 470, 430])
    for (const fitEffort of [undefined, "short"]) {
      const page = await browser.newPage({ viewport: { width, height: 700 }, reducedMotion: motion });
      const t0 = Date.now();
      await page.goto(`http://127.0.0.1:${port}/?mock`);
      // A cold dev server on a loaded host can drop the first module fetch: one reload.
      try {
        await page.waitForSelector('.acpmux-composer-box [contenteditable="true"]', { timeout: 150_000 });
      } catch {
        await page.reload();
        await page.waitForSelector('.acpmux-composer-box [contenteditable="true"]', { timeout: 300_000 });
      }
      await page.waitForSelector('button[data-menu="Model"]', { timeout: 300_000, state: "attached" });
      const loadMs = Date.now() - t0;
      await page.evaluate(() => document.fonts.ready);
      const run = await page.evaluate(holeFrames, {
        fitEffort,
        frames: 20,
        mod: `/@fs${path.resolve(w, "src/agent-session/acpmux/chatSnapshot/liveComposer.ts")}`,
      });
      const bad = run.frames ? run.frames.filter((f) => f.length).length : null;
      const row = {
        motion,
        width,
        fitEffort: fitEffort ?? "measured",
        loadMs,
        opened: run.opened,
        frames: run.frames?.length,
        bad,
        leaked: run.frames?.find((f) => f.length) ?? [],
        error: run.error,
      };
      console.log(JSON.stringify(row));
      results.push(row);
      await page.close();
    }
writeFileSync(process.argv[3], JSON.stringify(results, null, 1));
await browser.close();
await vite.close();

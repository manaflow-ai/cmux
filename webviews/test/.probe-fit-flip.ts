// Probe (not a test): log every quiet-row fit change while the real pane (?mock) loads and opens chats.
import path from "node:path";
import { chromium } from "playwright";
import { warmViteServer } from "./support/warmDevServer";

const width = Number(process.argv[2] ?? 700);
const webviews = path.resolve(import.meta.dir, "..");
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
await warmViteServer(vite, "/?mock");
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width, height: 700 } });
await page.addInitScript(() => {
  const t0 = performance.now();
  (window as any).__fit = [];
  const log = (what: string, bar: Element) => {
    const el = bar as HTMLElement;
    const items = [...el.querySelectorAll<HTMLElement>(".acpmux-picker-button, .acpmux-context-ring, .acpmux-mode, .acpmux-model")]
      .slice(0, 8)
      .map((n) => `${n.className.split(" ")[0]}:${Math.round(n.getBoundingClientRect().width)}:${(n.textContent ?? "").trim().slice(0, 24)}`);
    (window as any).__fit.push({
      t: Math.round(performance.now() - t0),
      what,
      cls: el.className,
      look: el.dataset.footerLook,
      extra: el.dataset.fitExtra,
      model: el.dataset.fitModel,
      effort: el.dataset.fitEffort,
      access: el.dataset.fitAccess,
      cw: el.clientWidth,
      items,
    });
  };
  new MutationObserver((records) => {
    for (const r of records) {
      const el = r.target as HTMLElement;
      if (r.type === "attributes" && el.classList?.contains("acpmux-composer-bar")) log(r.attributeName!, el);
      if (r.type === "childList")
        for (const n of r.addedNodes)
          if (n instanceof HTMLElement) for (const bar of [n, ...n.querySelectorAll(".acpmux-composer-bar")]) if (bar.classList?.contains("acpmux-composer-bar")) log("mount", bar);
    }
  }).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ["data-fit-extra", "data-fit-model", "data-fit-effort", "data-fit-access", "data-footer-look"] });
});
const { port } = vite.httpServer!.address() as { port: number };
await page.goto(`http://127.0.0.1:${port}/?mock`);
await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
await page.evaluate(() => (window as any).cmuxAcpmuxComposer?.({ plainFooter: true }));
await page.waitForTimeout(1500);
if (process.argv[3] === "sweep") {
  for (let w = 460; w >= 360; w -= 2) {
    await page.setViewportSize({ width: w, height: 700 });
    await page.waitForTimeout(60);
    const r = await page.evaluate(() => { const b = document.querySelector<HTMLElement>(".acpmux-composer-foot"); return b ? `${b.clientWidth} extra=${b.dataset.fitExtra ?? 0}` : "none"; });
    console.log("sweep", w, r);
  }
  process.exit(0);
}
const seeded = await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(120));
console.log("seed", JSON.stringify(seeded).slice(0, 200));
await page.waitForTimeout(3000);
const state = await page.evaluate(() => (window as any).cmuxAcpmuxDebug.chatState());
console.log("state", JSON.stringify(state).slice(0, 600));
const ids: string[] = (state?.sessions ?? []).map((s: any) => s.sessionId ?? s.id).filter(Boolean);
for (const id of ids.slice(0, 4)) {
  await page.evaluate((id) => (window as any).__fit.push({ t: -1, what: `select ${id}` }), id);
  await page.evaluate((id) => (window as any).cmuxAcpmuxDebug.selectSession(id), id);
  await page.waitForTimeout(2000);
}
await page.screenshot({ path: `/tmp/a018/probe-${width}.png` });
const fit = await page.evaluate(() => (window as any).__fit);
for (const f of fit) console.log(JSON.stringify(f));
await browser.close();
await vite.close();
process.exit(0);

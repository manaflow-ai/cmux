// Probe (not a test): before/after numbers and pictures of the quiet row (ask-018206d8b6).
// bun test/.probe-shots.ts LABEL
import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";

const label = process.argv[2] ?? "after";
const webviews = path.resolve(import.meta.dir, "..");
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
const browser = await chromium.launch({ headless: true });
const variant = "quiet-row-bypass";
await warmGalleryFrame(vite, "agent-pane.composer-row", { browser, params: { variant } });
const { port } = vite.httpServer!.address() as { port: number };
for (const reducedMotion of ["no-preference", "reduce"] as const) {
  const page = await browser.newPage({ viewport: { width: 470, height: 300 }, reducedMotion });
  let loops = 0;
  page.on("console", (m) => { if (m.text().includes("ResizeObserver loop")) loops++; });
  page.on("pageerror", (e) => { if (e.message.includes("ResizeObserver loop")) loops++; });
  await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.composer-row", { variant })}`);
  await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
  await page.evaluate(() => (window as any).cmuxAcpmuxComposer?.({ plainFooter: true }));
  await page.waitForSelector('.acpmux-composer-foot[data-footer-look="plain"] .acpmux-model');
  await page.evaluate(() => document.fonts.ready);
  await page.waitForTimeout(400);
  // Sample every frame while the pane narrows a pixel per frame and widens back.
  await page.evaluate(() => {
    const w = window as any;
    w.__samples = { frames: 0, double: 0, changes: 0, last: null as string | null };
    const foot = () => document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
    const drawn = (sel: string) =>
      [...foot().querySelectorAll<HTMLElement>(sel)].filter((el) => {
        const s = getComputedStyle(el);
        return s.display !== "none" && s.visibility !== "hidden";
      }).length;
    const tick = () => {
      const s = w.__samples;
      s.frames++;
      if (drawn(".acpmux-model .acpmux-model-name:not([data-short]), .acpmux-model .acpmux-model-short") > 1 || drawn('.acpmux-model [data-fit-part="effort"]') > 1) s.double++;
      const step = foot().dataset.fitExtra ?? "0";
      if (s.last !== null && step !== s.last) s.changes++;
      s.last = step;
      if (!w.__stop) requestAnimationFrame(tick);
    };
    requestAnimationFrame(tick);
  });
  for (let width = 470; width >= 360; width--) await page.setViewportSize({ width, height: 300 });
  for (let width = 360; width <= 470; width++) await page.setViewportSize({ width, height: 300 });
  const s = await page.evaluate(() => { (window as any).__stop = true; return (window as any).__samples; });
  for (const width of [430, 380]) {
    await page.setViewportSize({ width, height: 300 });
    await page.waitForTimeout(300);
    const at = await page.evaluate(() => {
      const f = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
      return `step=${f.dataset.fitExtra ?? 0} chip="${(f.querySelector(".acpmux-model")?.textContent ?? "").trim()}"`;
    });
    await page.locator(".acpmux-composer-foot").screenshot({ path: `/tmp/a018/shot-${label}-${reducedMotion}-${width}.png` });
    console.log(`${label} motion=${reducedMotion} width=${width} ${at}`);
  }
  console.log(`${label} motion=${reducedMotion} sweep: frames=${s.frames} double-drawn=${s.double} step-changes=${s.changes} (2 boundaries x2 directions => ~8 expected) ro-loops=${loops}`);
  await page.close();
}
await browser.close();
await vite.close();
process.exit(0);

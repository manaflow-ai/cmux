// Probe (not a test): run the quiet-row gallery plays and print each report.
import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
const webviews = path.resolve(import.meta.dir, "..");
const { createServer } = await import("vite");
const vite = await createServer({ configFile: path.join(webviews, "vite.config.gallery-dev.ts"), server: { port: 0, host: "127.0.0.1", strictPort: false }, logLevel: "error" });
await vite.listen();
const browser = await chromium.launch({ headless: true });
await warmGalleryFrame(vite, "agent-pane.composer-row", { browser, params: { variant: "quiet-row-bypass" } });
const { port } = vite.httpServer!.address() as { port: number };
for (const reducedMotion of ["no-preference", "reduce"] as const)
for (const variant of ["quiet-row-bypass", "quiet-row-bypass-leo-width", "quiet-row-bypass-narrow"]) {
  const page = await browser.newPage({ viewport: { width: 1000, height: 800 }, reducedMotion });
  const errors: string[] = [];
  page.on("pageerror", (e) => errors.push(e.message));
  await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.composer-row", { variant })}`);
  await page.waitForFunction(() => { const r = document.documentElement.dataset; return r.galleryReady === "error" || (r.galleryReady === "1" && Boolean(r.galleryPlay)); }, null, { timeout: 90_000 });
  const report = await page.evaluate(() => JSON.stringify((window as any).cmuxGalleryPlayReport ?? {}));
  const shows = await page.locator('.acpmux-composer-foot[data-footer-look="plain"] .acpmux-model').count();
  console.log(reducedMotion, variant, "errors", JSON.stringify(errors), "shows", shows, "report", report.slice(0, 300));
  await page.close();
}
await browser.close(); await vite.close(); process.exit(0);

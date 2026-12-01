// cmux-web-test-timeout: 300
// The model chip draws one label at a time: when the fit steps between "Opus 5.5 Medium" and
// "Opus Med", the form that leaves stops drawing in the same frame the new one starts (Leo,
// 2026-11-28: "this happens a lot on loading chat pages. it happened on restaring to update same bc
// of the same rendering situation"; his recording drew "Opus 5.GpusMedi..." before it settled).
//
// The short and family forms draw their words in ::before. Reduce Motion's clamp
// (shared/desktop.css) gives every ::before a 0.01ms transition of every property, and #67632's
// `transition: none` covered the spans only, so a hidden span's ::before kept drawing "Opus" for a
// frame over "Opus 5.5". The real pane (`?mock`), in both motion settings: hide and show each fit
// label in the chip, and read its ::before in the same frame.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-model-chip-one-label.test.ts", async () => {
  setDefaultTimeout(280_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const reducedMotion of ["no-preference", "reduce"] as const)
    test(`a fit label's words leave and come in the frame its form does (motion: ${reducedMotion})`, async () => {
      const page = await browser!.newPage({ viewport: { width: 470, height: 700 }, reducedMotion });
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/?mock`);
      await page.waitForSelector('button[data-menu="Model"] .acpmux-fit-label', {
        timeout: 240_000,
        state: "attached",
      });
      await page.evaluate(() => document.fonts.ready);
      const lagging = await page.evaluate(async () => {
        const out: string[] = [];
        const labels = [...document.querySelectorAll<HTMLElement>('button[data-menu="Model"] .acpmux-fit-label')];
        // raf-read: the read is a style read made in the same task as the write; the frame only paces the next change.
        // raf-read: the reads are computed style right after each write, not layout; the frame only lets
        // the previous visibility paint before the next write, so reading before paint is the point.
        const frame = () => new Promise((resolve) => requestAnimationFrame(resolve));
        for (const label of labels) {
          for (const visibility of ["hidden", "visible", "hidden"]) {
            label.style.setProperty("visibility", visibility, "important");
            const drawn = getComputedStyle(label, "::before").visibility;
            if (drawn !== visibility) out.push(`${label.dataset.label}: span ${visibility}, its words ${drawn}`);
            await frame();
          }
          label.style.removeProperty("visibility");
        }
        return { out, count: labels.length };
      });
      await page.close();
      expect(lagging.count).toBeGreaterThan(0);
      expect(lagging.out).toEqual([]);
    });
});

// Opening an expandable running tool row (`is-whole-open[aria-expanded="true"]`) adds `padding-block`
// to `.cv-tool__text` so the icon and chevron stay centred on the first line. The shimmer overlay
// (`.cv-row-shimmer`) must inherit that padding so the lit copy aligns pixel-for-pixel over the base
// words instead of shifting up into the padding box and producing a doubled glimmer.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("tool-row-shimmer-open-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/tool-row-shimmer.html?mode=opened");
    browser = await chromium.launch({ headless: true });
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const band of [undefined, "96px"] as const) {
    test(`opened running tool rows align the shimmer copy over the base words (${band ? "fixed band" : "default band"})`, async () => {
      const page = await browser.newPage({
        viewport: { width: 520, height: 520 },
        deviceScaleFactor: 2,
        reducedMotion: "no-preference",
      });
      try {
        const errors: string[] = [];
        page.on("pageerror", (error) => errors.push(error.message));
        const port = (vite.httpServer!.address() as { port: number }).port;
        const query = band ? `?mode=opened&band=${encodeURIComponent(band)}` : "?mode=opened";
        await page.goto(`http://127.0.0.1:${port}/test/browser/tool-row-shimmer.html${query}`);
        await page.waitForFunction(
          () => document.querySelectorAll("[data-fixture-state=running] .is-shimmer-active").length === 2,
        );
        await page.evaluate(() => document.fonts.ready);

        // Open both running non-shell rows so `.cv-tool.is-whole-open[aria-expanded="true"]` applies.
        const buttons = page.locator("button.cv-tool.is-whole-open.is-live");
        expect(await buttons.count()).toBe(2);
        await buttons.nth(0).click();
        await buttons.nth(1).click();
        await page.waitForFunction(
          () => document.querySelectorAll('button.cv-tool.is-whole-open.is-live[aria-expanded="true"]').length === 2,
        );

        const measured = await page.evaluate((fixedBand) => {
          const textRects = (root: Element, skip?: Element) => {
            const rects: { top: number; bottom: number; left: number; right: number }[] = [];
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
            for (let node = walker.nextNode(); node; node = walker.nextNode()) {
              const parent = node.parentElement;
              if (!parent || !node.textContent?.trim() || skip?.contains(parent)) continue;
              const range = document.createRange();
              range.selectNodeContents(node);
              for (const rect of range.getClientRects()) {
                if (rect.width > 0 && rect.height > 0) {
                  rects.push({ top: rect.top, bottom: rect.bottom, left: rect.left, right: rect.right });
                }
              }
            }
            return rects;
          };

          return [...document.querySelectorAll<HTMLElement>("button.cv-tool.is-whole-open.is-live")].map((row) => {
            const words = row.querySelector<HTMLElement>(".cv-tool__text")!;
            const shimmer = words.querySelector<HTMLElement>(":scope > .cv-row-shimmer")!;
            const bandEl = shimmer.querySelector<HTMLElement>(".cv-row-shimmer__band")!;
            const litEl = shimmer.querySelector<HTMLElement>(".cv-row-shimmer__lit")!;
            // Freeze mid-sweep where band and lit translations cancel out so the lit text sits directly over the base text.
            bandEl.style.animation = "none";
            litEl.style.animation = "none";
            bandEl.style.transform = fixedBand ? "translateX(50%)" : "translateX(25%)";
            litEl.style.transform = fixedBand ? "translateX(-50%)" : "translateX(-25%)";
            return {
              id: row.dataset.toolId!,
              expanded: row.getAttribute("aria-expanded"),
              paddingTop: parseFloat(getComputedStyle(words).paddingTop),
              shimmerPaddingTop: parseFloat(getComputedStyle(shimmer).paddingTop),
              baseRects: textRects(words, shimmer),
              litRects: textRects(litEl),
            };
          });
        }, Boolean(band));

        expect(errors).toEqual([]);
        expect(measured.map((row) => row.id)).toEqual(["detail-short", "detail-wrap"]);
        expect(measured[0]!.baseRects.length).toBe(1);
        expect(measured[1]!.baseRects.length).toBeGreaterThanOrEqual(2);
        for (const row of measured) {
          expect(row.expanded, row.id).toBe("true");
          expect(row.paddingTop, `${row.id} has vertical padding when opened`).toBeGreaterThan(0);
          expect(row.shimmerPaddingTop, `${row.id} shimmer inherits padding`).toBeCloseTo(row.paddingTop, 2);
          expect(row.litRects.length, `${row.id} line count`).toBe(row.baseRects.length);
          for (let i = 0; i < row.baseRects.length; i++) {
            const base = row.baseRects[i]!;
            const lit = row.litRects[i]!;
            expect(Math.abs(lit.top - base.top), `${row.id} line ${i} top`).toBeLessThanOrEqual(0.5);
            expect(Math.abs(lit.bottom - base.bottom), `${row.id} line ${i} bottom`).toBeLessThanOrEqual(0.5);
            expect(Math.abs(lit.left - base.left), `${row.id} line ${i} left`).toBeLessThanOrEqual(0.5);
            expect(Math.abs(lit.right - base.right), `${row.id} line ${i} right`).toBeLessThanOrEqual(0.5);
          }
        }
      } finally {
        await page.close();
      }
    });
  }
});

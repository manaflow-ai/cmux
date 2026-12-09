// cmux-web-test-timeout: 240
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { galleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("page-density.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;
  beforeAll(async () => {
    server = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { host: "127.0.0.1", port: 0, strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const entry of ["pages.settings"])
    for (const width of [480, 1000])
      for (const [density, scale] of [
        ["ultra-compact", 0.8],
        ["default", 1],
        ["spacious", 1.2],
      ] as const)
        test(`${entry} fits long labels at ${density} in ${width}px`, async () => {
          const page = await browser.newPage({ viewport: { width, height: 900 } });
          try {
            const port = (server.httpServer!.address() as { port: number }).port;
            await page.goto(`http://127.0.0.1:${port}${galleryFrame(entry, { variant: `density-${density}`, width })}`);
            await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
            expect(await page.evaluate(() => window.cmuxGalleryPlayReport?.error)).toBeUndefined();
            const metrics = await page.evaluate((settings) => {
              const surface = document.querySelector<HTMLElement>(settings ? ".content" : ".apps-page")!;
              const row = surface.querySelector<HTMLElement>(settings ? ".row" : ".apps-card")!;
              const title = row.querySelector<HTMLElement>(settings ? ".row-title" : ".apps-name");
              if (title)
                title.textContent = "A deliberately long label that needs to wrap without covering adjacent controls";
              const control = row.querySelector<HTMLElement>(settings ? ".row-control" : ".apps-card-actions");
              const label = row.querySelector<HTMLElement>(settings ? ".row-label" : ".apps-card-text");
              const style = getComputedStyle(row);
              const titleBox = label?.getBoundingClientRect();
              const controlBox = control?.getBoundingClientRect();
              return {
                overflow: surface.scrollWidth - surface.clientWidth,
                padding: Number.parseFloat(style.paddingTop),
                radius: Number.parseFloat(style.borderTopLeftRadius),
                overlap:
                  titleBox && controlBox
                    ? titleBox.left < controlBox.right - 1 &&
                      titleBox.right > controlBox.left + 1 &&
                      titleBox.top < controlBox.bottom - 1 &&
                      titleBox.bottom > controlBox.top + 1
                    : false,
              };
            }, entry === "pages.settings");
            expect(metrics.overflow).toBeLessThanOrEqual(1);
            expect(metrics.overlap).toBe(false);
            expect(metrics.padding).toBeCloseTo((entry === "pages.settings" ? 12 : 14) * scale, 1);
            if (entry === "pages.apps") expect(metrics.radius).toBeCloseTo(12 * scale, 1);
          } finally {
            await page.close();
          }
        });
});

import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("base-picker-loading-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "diff.branch-picker-loading", { browser, params: { variant: "pending" } });
    await warmGalleryFrame(vite, "diff.branch-picker-loading", { browser, params: { variant: "loaded" } });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });
  for (const theme of ["Apple System Colors Light", "Apple System Colors"])
    for (const width of [320, 680])
      test(`${theme} ${width}px: loading preserves branch row geometry and filter focus`, async () => {
        const page = await browser.newPage({ viewport: { width, height: 420 } });
        try {
          const port = (vite.httpServer!.address() as { port: number }).port;
          const open = async (variant: string) => {
            await page.goto(
              `http://127.0.0.1:${port}${galleryFrame("diff.branch-picker-loading", { variant, theme })}`,
            );
            await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryPlay));
            await page.locator(".base-picker-row").first().waitFor();
          };
          await open("pending");
          expect(await page.locator('[role="listbox"]').getAttribute("aria-busy")).toBe("true");
          expect(await page.locator('[role="option"]').count()).toBe(0);
          expect(await page.locator(".base-picker-input").evaluate((input) => input === document.activeElement)).toBe(
            true,
          );
          const pending = await page
            .locator(".base-picker-row")
            .evaluateAll((rows) => rows.map((row) => row.getBoundingClientRect().height));
          const groupHeight = await page
            .locator(".base-picker-group-header")
            .evaluate((row) => row.getBoundingClientRect().height);
          await open("loaded");
          expect(await page.locator('[role="option"]').count()).toBe(4);
          const loaded = await page
            .locator(".base-picker-row")
            .evaluateAll((rows) => rows.map((row) => row.getBoundingClientRect().height));
          expect(pending).toEqual(loaded);
          expect(
            await page.locator(".base-picker-group-header").evaluate((row) => row.getBoundingClientRect().height),
          ).toBe(groupHeight);
          await page.locator(".base-picker-input").press("Escape");
          expect(await page.locator(".base-picker-popover").count()).toBe(0);
          expect(
            await page.locator("#base-picker-button").evaluate((button) => button === document.activeElement),
          ).toBe(true);
        } finally {
          await page.close();
        }
      });
});

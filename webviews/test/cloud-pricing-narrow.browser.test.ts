// cmux-web-test-timeout: 240
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { galleryStageServer, type GalleryStageServer } from "./support/galleryStageServer";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("cloud-pricing-narrow.browser.test.ts", async () => {
  setDefaultTimeout(180_000);
  const entry = "agent-pane.cloud-plan-team";
  // The chat pane left by an 820 × 720 window with its sidebar open.
  const viewport = { width: 564, height: 668 };
  const params = { variant: "pricing", locale: "en", frame: "window", ...viewport };
  let server: GalleryStageServer;
  beforeAll(async () => {
    server = await galleryStageServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      warm: (vite) => warmGalleryFrame(vite, entry, { params }),
    });
  });
  afterAll(async () => server?.close());

  for (const engine of [chromium, webkit]) {
    test(`${engine.name()}: opening pricing keeps Plus and the focused Pro button in view`, async () => {
      const browser = await engine.launch({ headless: true });
      try {
        const page = await browser.newPage({ viewport });
        const url = new URL(galleryFrame(entry, params), server.origin);
        url.pathname = server.framePath;
        await page.goto(url.href);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        await page.evaluate(() => document.fonts.ready);
        const dialog = page.locator(".acpmux-cloud-pricing");
        const pro = dialog.locator('button[data-plan="next_pro"]');
        expect(await pro.evaluate((button) => button === document.activeElement)).toBe(true);
        expect(await dialog.evaluate((element) => element.scrollTop)).toBe(0);
        const top = await dialog.evaluate((element) => element.getBoundingClientRect().top);
        const bottom = await dialog.evaluate((element) => element.getBoundingClientRect().bottom);
        const plus = dialog.locator('[data-plan="next_plus"] .acpmux-pricing-card__price');
        expect(await plus.evaluate((element) => element.getBoundingClientRect().top)).toBeGreaterThanOrEqual(top);
        expect(await pro.evaluate((element) => element.getBoundingClientRect().bottom)).toBeLessThanOrEqual(bottom);
      } finally {
        await browser.close();
      }
    });
  }
});

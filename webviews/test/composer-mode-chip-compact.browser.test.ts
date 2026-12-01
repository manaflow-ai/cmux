// cmux-web-test-timeout: 300
// New Tab's mode chip at "Auto", measured in Chromium: its shield, label and chevron are spaced as the folder chip's glyph, label and chevron above it (cmux#68791). The stylesheet guard is composer-mode-chip-compact.test.ts.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-mode-chip-compact.browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const ENTRY = "agent-pane.new-tab";
  const { chromium } = await import("playwright");
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Awaited<ReturnType<typeof chromium.launch>>;
  beforeAll(async () => {
    server = await createServer({
      root: path.resolve(import.meta.dir, ".."),
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(server, ENTRY, { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  test("Auto: shield, label and chevron spaced as the folder chip's glyph, label and chevron", async () => {
    const port = (server.httpServer!.address() as { port: number }).port;
    const page = await browser.newPage({ viewport: { width: 900, height: 720 }, reducedMotion: "reduce" });
    try {
      await installPaintedFrames(page);
      await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY)}`);
      await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
      const MODE = ".nt-foot .acpmux-access-trigger";
      await page.locator(MODE).click();
      await page.locator('[role="menuitemradio"], [role="menuitem"]').filter({ hasText: /^Auto/ }).first().click();
      await page.waitForFunction(
        (sel) => document.querySelector(sel)?.firstChild?.textContent?.trim() === "Auto",
        `${MODE} .acpmux-mode-text`,
      );
      await page.mouse.move(1, 1);
      await page.evaluate(() => window.cmuxPaintFrame());
      const spacing = (selector: string) =>
        page.evaluate((sel) => {
          const chip = document.querySelector<HTMLElement>(sel)!;
          const box = chip.getBoundingClientRect();
          const parts = [...chip.children].map((child) => child.getBoundingClientRect());
          const [glyph, label, chevron] = [parts[0]!, parts[1]!, parts.at(-1)!];
          const round = (n: number) => Math.round(n * 2) / 2;
          return {
            lead: round(glyph.left - box.left),
            glyphToLabel: round(label.left - glyph.right),
            labelToChevron: round(chevron.left - label.right),
            trail: round(box.right - chevron.right),
          };
        }, selector);
      const mode = await spacing(MODE);
      const folder = await spacing(".nt-above .acpmux-location-button");
      expect(mode).toEqual(folder);
    } finally {
      await page.close();
    }
  });
});

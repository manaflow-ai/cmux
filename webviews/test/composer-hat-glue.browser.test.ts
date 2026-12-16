// cmux-web-test-timeout: 300
// Regression for Leo, 2026-12-13: "making newlines in composer, the composer hat doesn't track the movement well".
//
// The tray is an in-flow sibling immediately above the composer. Its visual bottom must stay on the
// same edge of the composer's visual top while the field grows and shrinks. Read both rects on every
// painted frame so a one-frame transform or measurement lag cannot hide between settled states.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-hat-glue.browser.test.ts", async () => {
  setDefaultTimeout(280_000);
  const ENTRY = "agent-pane.live-line-under-tray";
  const VARIANT = "thinking";
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;

  beforeAll(async () => {
    server = await createServer({
      root: webviews,
      configFile: path.resolve(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(server, ENTRY, { browser, params: { variant: VARIANT } });
  });

  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  const settle = (page: Page) =>
    page.evaluate(async () => {
      for (let i = 0; i < 8; i++) await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
      for (const animation of document.getAnimations()) {
        const end = animation.effect?.getComputedTiming().endTime;
        if (typeof end === "number" && Number.isFinite(end)) animation.finish();
      }
      for (let i = 0; i < 3; i++) await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
    });

  test("the tray stays glued to the composer through Shift-Enter and Backspace", async () => {
    const port = (server.httpServer!.address() as { port: number }).port;
    const page = await browser.newPage({ viewport: { width: 760, height: 520 }, deviceScaleFactor: 1 });
    try {
      await installPaintedFrames(page);
      await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT })}`);
      await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
      await page.waitForSelector(".acpmux-running-tray");
      await page.locator(".acpmux-composer-box .ProseMirror").click();
      await page.keyboard.type("seed");
      await settle(page);

      const restingGap = await page.evaluate(() => {
        const tray = document.querySelector<HTMLElement>(".acpmux-dock > .acpmux-running-tray")!;
        const composer = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
        return tray.getBoundingClientRect().bottom - composer.getBoundingClientRect().top;
      });

      await page.evaluate(() => {
        const state = window as unknown as {
          __hatFrames: { at: number; gap: number; trayBottom: number; composerTop: number }[];
          __hatSampling: boolean;
        };
        state.__hatFrames = [];
        state.__hatSampling = true;
        // Each frame as it painted (paintedFrames.ts): the hats bottom against the composers top.
        window.cmuxAfterPaint(() => {
          if (!state.__hatSampling) return false;
          const tray = document.querySelector<HTMLElement>(".acpmux-dock > .acpmux-running-tray");
          const composer = document.querySelector<HTMLElement>(".acpmux-composer-box");
          if (tray && composer) {
            const trayRect = tray.getBoundingClientRect();
            const composerRect = composer.getBoundingClientRect();
            state.__hatFrames.push({
              at: performance.now(),
              gap: trayRect.bottom - composerRect.top,
              trayBottom: trayRect.bottom,
              composerTop: composerRect.top,
            });
          }
        });
      });

      for (let i = 0; i < 4; i++) await page.keyboard.press("Shift+Enter");
      for (let i = 0; i < 4; i++) await page.keyboard.press("Backspace");
      // fixed-wait: the composer's growth settles over its own transition; frames keep being sampled while it runs, and nothing else signals its end.
      await page.waitForTimeout(700);
      const frames = await page.evaluate(() => {
        const state = window as unknown as {
          __hatFrames: { at: number; gap: number; trayBottom: number; composerTop: number }[];
          __hatSampling: boolean;
        };
        state.__hatSampling = false;
        return state.__hatFrames;
      });
      const deviations = frames.map((sample) => Math.abs(sample.gap - restingGap));
      const worstGap = deviations.length === 0 ? Number.POSITIVE_INFINITY : Math.max(...deviations);
      console.log(
        `COMPOSER_HAT_GLUE ${JSON.stringify({
          restingGap: Number(restingGap.toFixed(3)),
          worstGap: Number(worstGap.toFixed(3)),
          frames: frames.length,
          first: frames[0],
          last: frames.at(-1),
        })}`,
      );
      expect(frames.length).toBeGreaterThan(20);
      expect(worstGap).toBeLessThanOrEqual(0.5);
    } finally {
      await page.close();
    }
  });
});

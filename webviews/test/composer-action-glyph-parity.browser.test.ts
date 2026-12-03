// cmux-web-test-timeout: 300
// +, Stop and the mic measured in Chromium: the chat's running composer (also over art) and New Tab draw + at the mic's glyph size, line weight and ink, and Stop's size and line (cmux#68791). The stylesheet guard is composer-action-glyph-parity.test.ts.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { PLUS_PICKER } from "../src/agent-session/acpmux/composerSelectors";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-action-glyph-parity.browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const CHAT = { entry: "agent-pane.feel-tray", params: { variant: "one", width: "normal" } }; // Stop beside the mic
  const NEW_TAB = { entry: "agent-pane.new-tab", params: {} };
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
    await warmGalleryFrame(server, CHAT.entry, { browser, params: CHAT.params });
    await warmGalleryFrame(server, NEW_TAB.entry, { browser, params: NEW_TAB.params });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const [name, stage, seeThrough] of [
    ["the chat", CHAT, false],
    ["the chat over art", CHAT, true],
    ["New Tab", NEW_TAB, false],
  ] as const)
    test(`${name}: + draws as the mic does`, async () => {
      const port = (server.httpServer!.address() as { port: number }).port;
      const page = await browser.newPage({
        viewport: { width: 900, height: 720 },
        deviceScaleFactor: 2,
        reducedMotion: "reduce",
      });
      try {
        await installPaintedFrames(page);
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(stage.entry, stage.params)}`);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        if (seeThrough) await page.evaluate(() => document.documentElement.setAttribute("data-cmux-see-through", ""));
        await page.addStyleTag({ content: "* { transition: none !important; }" });
        const PLUS = PLUS_PICKER;
        const MIC = ".acpmux-composer-actions .acpmux-mic";
        await page.locator(MIC).first().waitFor();
        await page.mouse.move(1, 1);
        await page.evaluate(() => window.cmuxPaintFrame());
        const read = (selector: string) =>
          page.evaluate((sel) => {
            const svg = document.querySelector<HTMLElement>(sel)!.querySelector("svg")!;
            const box = svg.getBoundingClientRect();
            const style = getComputedStyle(svg);
            return {
              glyph: `${box.width.toFixed(1)}x${box.height.toFixed(1)}`,
              stroke: style.strokeWidth,
              color: style.color,
            };
          }, selector);
        const plus = await read(PLUS);
        const mic = await read(MIC);
        expect(plus).toEqual(mic);
        if (stage === CHAT) {
          const stop = await read(".acpmux-composer-actions .acpmux-send.acpmux-cancel");
          expect({ glyph: plus.glyph, stroke: plus.stroke }).toEqual({ glyph: stop.glyph, stroke: stop.stroke });
        }
      } finally {
        await page.close();
      }
    });
});

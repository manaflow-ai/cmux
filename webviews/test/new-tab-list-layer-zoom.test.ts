// cmux-web-test-timeout: 300
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

// New Tab's `.nt-composer` carries the density's zoom (`--cmux-composer-zoom`) and `.nt-screen` around it
// does not. The `@` and `/` lists draw in a layer inside the zoomed composer (backdropLayer.tsx
// ComposerListLayer): it measured itself against its offset parent, so at Compact the list drew 0.9
// times the box's width, left of the box and far above it.
await requireBrowserLane("new-tab-list-layer-zoom.test.ts", async () => {
  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip("new-tab-list-layer-zoom.test.ts", engine[0], engine[1])) engines.push(engine);
  if (engines.length === 0) return;
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    await warmGalleryFrame(vite, "agent-pane.new-tab", { browser: [...browsers.values()][0] });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  for (const [engine] of engines) {
    test(`${engine}: the @ list stands on the box at every composer zoom`, async () => {
      const page = await browsers.get(engine)!.newPage({ viewport: { width: 1400, height: 1000 } });
      const port = (vite.httpServer!.address() as { port: number }).port;
      try {
        for (const zoom of ["0.9", "1", "1.2"]) {
          await page.goto(
            `http://127.0.0.1:${port}${galleryFrame("agent-pane.new-tab", { variant: "minimal-default", width: 1400 })}`,
          );
          await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
          await page.evaluate(
            (value) => document.documentElement.style.setProperty("--cmux-composer-zoom", value),
            zoom,
          );
          await page.locator(".nt-box [contenteditable]").click();
          await page.keyboard.type("@");
          await page.locator(".acpmux-composer-list-layer > .acpmux-slash-menu").waitFor();
          const placed = await page.evaluate(() => {
            const box = document.querySelector(".nt-box")!.getBoundingClientRect();
            const list = document
              .querySelector(".acpmux-composer-list-layer > .acpmux-slash-menu")!
              .getBoundingClientRect();
            return { left: list.left - box.left, right: list.right - box.right, gap: box.top - list.bottom };
          });
          expect({ zoom, left: Math.round(placed.left), right: Math.round(placed.right) }).toEqual({
            zoom,
            left: 0,
            right: 0,
          });
          // 6 px in the composer's own pixels, drawn at its zoom.
          expect(Math.abs(placed.gap - 6 * Number(zoom))).toBeLessThan(0.6);
        }
      } finally {
        await page.close();
      }
    });
  }
});

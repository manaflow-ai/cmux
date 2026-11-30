// cmux-web-test-timeout: 300
// Hat header, line row and composer + measured in Chromium: their leading glyphs share one horizontal centre and their words share one x at wide and narrow widths (cmux#68791). The stylesheet guard is hat-line-icon-column.test.ts.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("hat-line-icon-column.browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const ENTRY = "agent-pane.feel-tray";
  const PARAMS = { variant: "one", width: "normal" };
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
    await warmGalleryFrame(server, ENTRY, { browser, params: PARAMS });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const [label, width] of [
    ["wide", 900],
    ["narrow", 360],
  ] as const)
    test(`${label} (${width}px): hat header, line row and + share one glyph centre and one text x`, async () => {
      const port = (server.httpServer!.address() as { port: number }).port;
      const page = await browser.newPage({
        viewport: { width, height: 720 },
        deviceScaleFactor: 2,
        reducedMotion: "reduce",
      });
      try {
        await installPaintedFrames(page);
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, PARAMS)}`);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        await page.locator(".acpmux-agent-line__button > .acpmux-lineage__icon svg").first().waitFor();
        await page.mouse.move(1, 1);
        await page.evaluate(() => window.cmuxPaintFrame());
        const m = await page.evaluate(() => {
          const center = (sel: string) => {
            const r = document.querySelector<HTMLElement>(sel)!.getBoundingClientRect();
            return r.x + r.width / 2;
          };
          const textX = (sel: string) => {
            const el = document.querySelector<HTMLElement>(sel)!;
            const node = [el, ...el.querySelectorAll("*")]
              .flatMap((n) => [...n.childNodes])
              .find((n) => n.nodeType === 3 && n.textContent?.trim());
            const range = document.createRange();
            range.selectNodeContents(node!);
            return range.getBoundingClientRect().x;
          };
          const prompt = document.querySelector<HTMLElement>(
            ".acpmux-composer [contenteditable], .acpmux-composer textarea",
          )!;
          return {
            hatGlyph: center(".acpmux-running-tray__head svg"),
            lineGlyph: center(".acpmux-agent-line__button > .acpmux-lineage__icon svg"),
            plusGlyph: center(".acpmux-composer-plus svg"),
            hatWords: textX(".acpmux-running-tray__kind-text"),
            lineWords: textX(".acpmux-agent-line__button > .acpmux-summary-text"),
            promptWords: prompt.getBoundingClientRect().x + parseFloat(getComputedStyle(prompt).paddingLeft),
            foldDivider: getComputedStyle(
              document.querySelector(".acpmux-running-tray__fold")!,
              "::before",
            ).borderTopColor,
            seamDivider: getComputedStyle(
              document.querySelector(".acpmux-running-tray[data-card]")!,
              "::after",
            ).borderTopColor,
          };
        });
        expect(Math.abs(m.lineGlyph - m.plusGlyph)).toBeLessThanOrEqual(1);
        expect(Math.abs(m.lineGlyph - m.hatGlyph)).toBeLessThanOrEqual(1);
        expect(Math.abs(m.lineWords - m.promptWords)).toBeLessThanOrEqual(1);
        expect(Math.abs(m.lineWords - m.hatWords)).toBeLessThanOrEqual(1);
        expect(m.seamDivider).toBe(m.foldDivider);
      } finally {
        await page.close();
      }
    });
});

// Expanded non-shell ToolRows (`is-whole-open[aria-expanded="true"]`) add vertical padding to align
// wrapped text with the icon on line 1. The live shimmer overlay (`.cv-row-shimmer`) must inherit
// that padding with border-box sizing so its lit copy stays locked to the title baseline instead of
// ghosting/double-rendering 6px above the title while open and snapping on collapse.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("tool-row-shimmer-expanded-browser.test.ts", async () => {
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
    await warmViteServer(vite, "/test/browser/tool-row-shimmer.html");
    browser = await chromium.launch({ headless: true });
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const [label, width] of [
    ["single-line", 820],
    ["wrapped", 340],
  ] as const) {
    test(`expanded running is-whole-open row (${label}) aligns shimmer overlay on the title baseline through collapse`, async () => {
      const page = await browser.newPage({
        viewport: { width, height: 420 },
        deviceScaleFactor: 2,
        reducedMotion: "no-preference",
      });
      try {
        const errors: string[] = [];
        page.on("pageerror", (error) => errors.push(error.message));
        const port = (vite.httpServer!.address() as { port: number }).port;
        await page.goto(`http://127.0.0.1:${port}/test/browser/tool-row-shimmer.html?expanded=1`);
        const button = page.locator("[data-fixture-expanded] button.cv-tool.is-toggle.is-whole-open");
        await button.waitFor();
        await page.evaluate(() => document.fonts.ready);

        const measureAlignment = () =>
          page.evaluate(() => {
            const row = document.querySelector<HTMLElement>("[data-fixture-expanded] button.cv-tool")!;
            const words = row.querySelector<HTMLElement>(".cv-tool__text")!;
            const shimmer = words.querySelector<HTMLElement>(":scope > .cv-row-shimmer")!;
            const band = shimmer.querySelector<HTMLElement>(".cv-row-shimmer__band")!;
            const lit = shimmer.querySelector<HTMLElement>(".cv-row-shimmer__lit")!;
            shimmer.classList.add("is-shimmer-active");
            band.style.animation = "none";
            lit.style.animation = "none";
            band.style.transform = "translateX(0%)";
            lit.style.transform = "translateX(0%)";
            const firstTextRect = (root: Node, skip: Node | null) => {
              const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
              let current: Node | null;
              while ((current = walker.nextNode())) {
                if (skip && skip.contains(current)) continue;
                if (current.textContent && current.textContent.trim().length > 0) {
                  const range = document.createRange();
                  range.selectNodeContents(current);
                  return range.getBoundingClientRect();
                }
              }
              return null;
            };
            const baseRect = firstTextRect(words, shimmer)!;
            const litRect = firstTextRect(lit, null)!;
            return {
              expanded: row.getAttribute("aria-expanded"),
              baseTop: baseRect.top,
              litTop: litRect.top,
              baseLeft: baseRect.left,
              litLeft: litRect.left,
              paddingTop: parseFloat(getComputedStyle(words).paddingTop),
              shimmerPaddingTop: parseFloat(getComputedStyle(shimmer).paddingTop),
              boxSizing: getComputedStyle(shimmer).boxSizing,
            };
          });

        // Expand the running tool call so `.is-whole-open[aria-expanded="true"]` adds vertical padding.
        await button.click();
        await page.waitForFunction(
          () =>
            document.querySelector("[data-fixture-expanded] button.cv-tool")?.getAttribute("aria-expanded") === "true",
        );
        const open = await measureAlignment();
        expect(open.expanded).toBe("true");
        expect(open.paddingTop).toBeGreaterThan(0);
        expect(open.boxSizing).toBe("border-box");
        expect(open.shimmerPaddingTop).toBeCloseTo(open.paddingTop, 1);
        expect(Math.abs(open.litTop - open.baseTop)).toBeLessThanOrEqual(0.5);
        expect(Math.abs(open.litLeft - open.baseLeft)).toBeLessThanOrEqual(0.5);

        // Collapse it again and confirm the shimmer overlay stays locked to the title baseline.
        await button.click();
        await page.waitForFunction(
          () =>
            document.querySelector("[data-fixture-expanded] button.cv-tool")?.getAttribute("aria-expanded") === "false",
        );
        const closed = await measureAlignment();
        expect(closed.expanded).toBe("false");
        expect(Math.abs(closed.litTop - closed.baseTop)).toBeLessThanOrEqual(0.5);
        expect(Math.abs(closed.litLeft - closed.baseLeft)).toBeLessThanOrEqual(0.5);
        expect(errors).toEqual([]);
      } finally {
        await page.close();
      }
    });
  }
});

// A failed background task's notice never draws past its row (Leo, 2026-11-29: "ok so failed tasks
// make overlays we need to help this"). Its line is one line high (conversation.css
// `.cv-received > .cv-disclosure__line`, model.ts `lineRow()`), and the next row is placed right under
// it. A long task name in the chip left the title under 8em, so the line, a `.cv-fit-row` that wraps
// (cardFit.css), put the title on a second line under the chip: out of its one-line box, over the
// next row ("Worked for 6s", the next reply). In a real layout (test/browser/failed-notice-row.harness.tsx),
// at a wide and a narrow pane, every part of each line stays inside the line, and its title shows.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
// FAILED_NOTICE_CAPTURE=DIR writes each width's 2x screenshot there.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("failed-notice-row-browser.test.ts", async () => {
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
    await warmViteServer(vite, "/test/browser/failed-notice-row.html");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const width of [760, 560, 420, 300] as const)
    test(`${width}px: a failed task's notice line stays on its one line`, async () => {
      const page = await browser.newPage({ viewport: { width: width + 48, height: 400 }, deviceScaleFactor: 2 });
      try {
        const errors: string[] = [];
        page.on("pageerror", (error) => errors.push(error.message));
        const port = (vite.httpServer!.address() as { port: number }).port;
        await page.goto(`http://127.0.0.1:${port}/test/browser/failed-notice-row.html?width=${width}`);
        await page.locator(".cv-received.cv-notice").nth(2).waitFor();
        await page.evaluate(() => document.fonts.ready);
        const capture = process.env.FAILED_NOTICE_CAPTURE;
        if (capture) await page.screenshot({ path: path.join(capture, `failed-notice-${width}.png`), fullPage: true });
        const lines = await page.evaluate(() =>
          [...document.querySelectorAll<HTMLElement>(".cv-received.cv-notice > .cv-disclosure__line")].map((line) => {
            const box = line.getBoundingClientRect();
            const parts = [...line.querySelectorAll<HTMLElement>("*")]
              .filter((el) => {
                const r = el.getBoundingClientRect();
                return r.width > 0 && r.height > 0 && getComputedStyle(el).visibility !== "hidden";
              })
              .map((el) => {
                const r = el.getBoundingClientRect();
                return { cls: el.className.toString(), top: r.top - box.top, bottom: r.bottom - box.bottom };
              });
            const title = line.querySelector(".cv-notice__title")!.getBoundingClientRect();
            const end = line.querySelector(".cv-notice__end")!.getBoundingClientRect();
            return {
              height: box.height,
              below: parts.filter((p) => p.bottom > 0.5 || p.top < -0.5),
              titleWidth: title.width,
              endInside: end.right <= box.right + 0.5 && end.width > 0,
            };
          }),
        );
        expect(lines.length).toBe(3);
        for (const line of lines) {
          // Nothing draws above or below the line's one-line box, the room model.ts gives it.
          expect(line.below).toEqual([]);
          // The title keeps its room on the line, its outcome "(exit 5)" never cut.
          expect(line.titleWidth).toBeGreaterThan(0);
          expect(line.endInside).toBe(true);
        }
        expect(errors).toEqual([]);
      } finally {
        await page.close();
      }
    });
});

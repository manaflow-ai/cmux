// l10n-allow-file: browser measurements of synthetic fixtures, not shipped UI.
// A prompt's hover row (its age, Copy, Edit, Fork) ends on its bubble's right edge in every state,
// as a waiting steer's Send now does (https://github.com/manaflow-ai/cmux/issues/74115): under a
// prompt whose turn still ran, Edit's and Fork's places were invisible boxes at the row's end, so the
// age and Copy the person saw stopped two buttons short of the bubble's edge. Now no control of the
// row is invisible, and the last one's glyph ends on the bubble's edge, short and wrapping, at every
// pane width, with an attachment, and before and after the turn ends, without the row changing width; a
// waiting steer's Send now ends there too.
// Real Chromium on the harness (test/browser/user-action-row-edge.harness.tsx).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("user-action-row-edge-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const HARNESS = "/test/browser/user-action-row-edge.html";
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
    await warmViteServer(vite, HARNESS);
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const width of [960, 600, 360]) {
    test(`every prompt's hover row ends on its bubble's edge at ${width}px`, async () => {
      const page = await browser.newPage({ viewport: { width, height: 1400 }, deviceScaleFactor: 2 });
      try {
        const port = (vite.httpServer!.address() as { port: number }).port;
        await page.goto(`http://127.0.0.1:${port}${HARNESS}`);
        await page.locator('[data-case="no-actions"] .cv-user__actions').waitFor();
        await page.evaluate(() => document.fonts.ready);
        const rows = await page.evaluate(() =>
          [...document.querySelectorAll<HTMLElement>(".cv-user[data-case]")].map((row) => {
            const bubble = row.querySelector(".cv-user__bubble")!.getBoundingClientRect();
            // The end slot's controls; a hidden item is a control's description (aria-describedby), not drawn.
            const controls = [...row.querySelectorAll(".cv-user__actions .cv-row-slots__actions > :not([hidden])")];
            // The last control's ink: Send now's words on a waiting steer, else the last glyph.
            const sendNow = row.querySelector(".cv-user__send-now");
            const words = sendNow && document.createRange();
            words?.selectNodeContents(sendNow!);
            const glyph = words
              ? words.getBoundingClientRect()
              : [...row.querySelectorAll(".cv-user__actions .cv-iconbtn > svg")].at(-1)?.getBoundingClientRect();
            return {
              name: row.dataset.case!,
              bubbleRight: bubble.right,
              lastGlyphRight: glyph?.right ?? null,
              labels: controls.map((control) => control.getAttribute("aria-label")),
              // A waiting steer keeps its hover group's room while it fades (opacity), never an invisible box.
              hidden: [...row.querySelectorAll(".cv-user__actions .cv-iconbtn")]
                .filter((control) => getComputedStyle(control).visibility !== "visible")
                .map((control) => control.className),
              rowRight: row.querySelector(".cv-user__actions")!.getBoundingClientRect().right,
              rowWidth: row.querySelector(".cv-user__actions")!.getBoundingClientRect().width,
            };
          }),
        );
        console.log("USER_ACTION_ROW_EDGE", JSON.stringify({ width, rows }));
        expect(rows.map((row) => row.name)).toEqual([
          "running-wide",
          "running-short",
          "ended-wide",
          "ended-short",
          "running-attachment",
          "latest-only-fork",
          "no-actions",
          "queued",
        ]);
        for (const row of rows) {
          // No invisible placeholder anywhere in the row: what holds a place is drawn.
          expect({ name: row.name, hidden: row.hidden }).toEqual({ name: row.name, hidden: [] });
          expect(row.lastGlyphRight).not.toBeNull();
          expect({ name: row.name, off: Math.abs(row.lastGlyphRight! - row.bubbleRight) <= 1 }).toEqual({
            name: row.name,
            off: true,
          });
        }
        // The turn ending changes no control's place: the same controls, the same row width.
        const byName = new Map(rows.map((row) => [row.name, row]));
        for (const size of ["wide", "short"]) {
          const running = byName.get(`running-${size}`)!;
          const ended = byName.get(`ended-${size}`)!;
          expect(running.labels.length).toBe(ended.labels.length);
          expect(Math.abs(running.rowWidth - ended.rowWidth)).toBeLessThanOrEqual(1);
        }
      } finally {
        await page.close();
      }
    });
  }
});

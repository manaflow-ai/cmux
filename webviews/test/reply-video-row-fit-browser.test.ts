// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A web video from a site that keeps the click draws as one row (▶ name · site · Load video), and the row
// fits the message it is in: in a person's sent message, whose bubble is narrower than a reply, the row
// ran past the bubble's padding and its name shrank to nothing, because the site and Load could not
// shrink (capture of PR 74828 on the build host, 2026-12-05). In a narrow message the site and Load now go
// to a second line, so the name and the site both stay readable, and Load stays whole inside the row.
//
// Real Chromium and WebKit from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("reply-video-row-fit-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const engines = { chromium, webkit } as const;
  const browsers: Partial<Record<keyof typeof engines, Browser>> = {};
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/transcript-follow.html");
    for (const name of Object.keys(engines) as (keyof typeof engines)[]) {
      try {
        browsers[name] = await engines[name].launch({ headless: true });
      } catch (error) {
        if (process.env.GITHUB_ACTIONS === "true") throw error;
        console.warn(`reply-video-row-fit-browser: ${name} cannot launch here: ${String(error).split("\n")[0]}`);
      }
    }
  });
  afterAll(async () => {
    for (const each of Object.values(browsers)) await each?.close();
    await vite?.close();
  });

  const SOURCES = ["https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/"];
  const ELSEWHERE = "https://media.example.com/recordings/login-flow-walkthrough.mp4";
  const at = Date.now() - 60_000;
  // A sent prompt draws as Markdown only when it is written in it (promptMarkdown.ts), as this one is.
  const text = `The same flow from the [docs site](https://docs.example.com/login):\n\n${ELSEWHERE}`;
  const rows = [
    { id: "ask", kind: "user", version: 1, at, text },
    { id: "answer", kind: "assistant", version: 1, at: at + 1_000, text },
  ];

  for (const name of Object.keys(engines) as (keyof typeof engines)[])
    for (const width of [420, 900])
      test(`${name} at ${width} px: the Load row fits its message, its name shows, Load is whole`, async () => {
        const browser = browsers[name];
        if (!browser) return;
        const page = await browser.newPage({ viewport: { width, height: 700 } });
        const { port } = vite!.httpServer!.address() as { port: number };
        await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
        await page.waitForFunction(() => "__showRows" in window && "__videoChipHost" in window);
        await page.evaluate(
          (sources) => (window as unknown as { __videoChipHost(s: string[]): Promise<void> }).__videoChipHost(sources),
          SOURCES,
        );
        await page.evaluate((all) => (window as unknown as { __showRows(rows: unknown): void }).__showRows(all), rows);
        await page.waitForFunction(
          () => document.querySelectorAll(".cv-media.is-remote .cv-image-placeholder__load").length === 2,
        );
        const boxes = await page.evaluate(() =>
          [...document.querySelectorAll<HTMLElement>(".cv-media.is-remote")].map((row) => {
            // The message's own text column: the bubble's (or the reply's) paragraph.
            const column = row.closest("p")!.getBoundingClientRect();
            const box = row.getBoundingClientRect();
            const load = row.querySelector(".cv-image-placeholder__load")!.getBoundingClientRect();
            const label = row.querySelector(".cv-media__label")!.getBoundingClientRect();
            const host = row.querySelector(".cv-media__host")!.getBoundingClientRect();
            return {
              user: Boolean(row.closest(".cv-user")),
              overColumn: Math.round(box.right - column.right),
              loadOut: Math.round(load.right - box.right),
              label: Math.round(label.width),
              host: Math.round(host.width),
            };
          }),
        );
        console.log(`reply-video-row-fit ${name} ${width} ${JSON.stringify(boxes)}`);
        expect(boxes.length).toBe(2);
        expect(boxes.some((box) => box.user)).toBe(true);
        for (const box of boxes) {
          expect(box.overColumn).toBeLessThanOrEqual(0);
          expect(box.loadOut).toBeLessThanOrEqual(0);
          // The file's name keeps some room (it is what the row is about), and so does its site.
          expect(box.label).toBeGreaterThanOrEqual(24);
          expect(box.host).toBeGreaterThanOrEqual(24);
        }
        await page.close();
      });
});

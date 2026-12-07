// cmux-web-test-timeout: 240
// The open composer hat's right column (cmux#65782, the person: the strip's "right-edge icons are not on one
// vertical line": the header's panel toggle, the lines' chevrons and the composer's mic each at another x). The
// play (ComposerHatLineDeck.gallery.ts `rightColumn`) opens the hat and throws when the panel button or a line's
// chevron is off the mic's centre, or a line's stop off the send button's, by over half a pixel; this runs it in
// real Chromium at a wide and a narrow pane.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("composer-hat-right-column.browser.test.ts", async () => {
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("composer-hat-right-column: skipping (run `bunx playwright install chromium`)");
    describe.skip("composer hat right column", () => test("chromium", () => {}));
    return;
  }
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const ENTRY = "agent-pane.composer-hat-line-deck";
  const ENTRY_PATH = "src/agent-session/acpmux/subagents/ComposerHatLineDeck.gallery.ts";
  const stageURL = (variant: string) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}/gallery/frame.html?entry=${ENTRY}&entryPath=${ENTRY_PATH}&variant=${variant}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    for (const file of [ENTRY_PATH, "src/gallery/frame/agentPane.ts"])
      if ((await warmViteServer(vite, `/gallery/${file}`)) === 0)
        throw new Error(`warmViteServer: ${file} imports nothing; is it served?`);
    browser = await chromium.launch({ headless: true });
    // The first load can run Vite's dependency optimizer and reload mid-compile.
    const warm = await browser.newPage({ viewport: { width: 900, height: 480 } });
    await warm.goto(stageURL("trail-commands"));
    for (;;) {
      try {
        await warm.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, { timeout: 0 });
        break;
      } catch (error) {
        if (!/context was destroyed|navigat/i.test(String(error))) throw error;
      }
    }
    await warm.close();
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const width of [900, 420])
    test(`at ${width} px the panel button, every chevron and the mic share one centre`, async () => {
      const page = await browser!.newPage({ viewport: { width, height: 480 } });
      try {
        await page.goto(stageURL("trail-commands-open"));
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        const report = await page.evaluate(
          () =>
            (window as Window & { cmuxGalleryPlayReport?: { status: string; error?: string } }).cmuxGalleryPlayReport,
        );
        console.log(`hat-right-column @${width}: ${report?.status} ${report?.error ?? ""}`.slice(0, 600));
        expect(report?.error).toBeUndefined();
        expect(report?.status).toBeDefined();
      } finally {
        await page.close();
      }
    });
});

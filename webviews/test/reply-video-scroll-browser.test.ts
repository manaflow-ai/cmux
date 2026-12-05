// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Scrolling a chat with ten web videos in its history stays smooth, and only the players near the view
// mount (Lawrence, 2026-12-04, "can we handle videos better": every PR clip now plays inline with its
// poster, so the chat holds real players where it held empty cards). The chat is 60 turns; ten replies
// name a PR clip in a sentence (`[clip](https://raw.githubusercontent.com/…/clipN.mp4)`), which the
// host answers with a real MP4. The reader scrolls from the latest message to the top and back, 48 px a
// frame, three times; each frame's interval is recorded after it painted (support/paintedFrames.ts).
// Printed per engine: p50, p95 and max frame interval, long frames (over 50 ms), the most <video>
// elements mounted at once, and `media.load` asks. The budget is loose (perf never blocks a merge);
// the numbers are the report: the PR compares them with the same bench on its base.
//
// Real Chromium and WebKit from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("reply-video-scroll-browser.test.ts", async () => {
  setDefaultTimeout(600_000);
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
        console.warn(`reply-video-scroll-browser: ${name} cannot launch here: ${String(error).split("\n")[0]}`);
      }
    }
  });
  afterAll(async () => {
    for (const each of Object.values(browsers)) await each?.close();
    await vite?.close();
  });

  const SOURCES = ["https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/"];
  const VIDEOS = 10;
  let at = Date.now() - 86_400_000;
  const row = (id: string, kind: string, text: string) => ({ id, kind, text, version: 1, at: (at += 1_000) });
  const prose = (index: number) =>
    `Turn ${index}. The column now stops at the window edge, and the strip can no longer be narrower than ` +
    "the window. The fleet ran the focused suites and both passed on the new head.";
  const rows = Array.from({ length: 60 }, (_, index) => {
    const video = index % 6 === 0 && index / 6 < VIDEOS;
    const clip = `https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/clip-${index}.mp4`;
    return [
      row(`t${index}-user`, "user", `Question ${index}: did the fix hold?`),
      row(
        `t${index}-answer`,
        "assistant",
        video
          ? `${prose(index)}\n\n**Shots and clip:** the PR body has a before/after table and a [clip](${clip}), captured on the build host.`
          : `${prose(index)}\n\n${prose(index + 1)}`,
      ),
    ];
  }).flat();

  for (const name of Object.keys(engines) as (keyof typeof engines)[])
    test(`${name}: scrolling a chat with ${VIDEOS} PR clips in its history`, async () => {
      const browser = browsers[name];
      if (!browser) return;
      const page = await browser.newPage({ viewport: { width: 900, height: 800 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window && "__videoChipHost" in window);
      await page.evaluate(
        (sources) => (window as unknown as { __videoChipHost(s: string[]): Promise<void> }).__videoChipHost(sources),
        SOURCES,
      );
      await page.evaluate((all) => (window as unknown as { __showRows(rows: unknown): void }).__showRows(all), rows);
      const report = await page.evaluate(async (step) => {
        const node = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        for (let settle = 0; settle < 30; settle++) await window.cmuxPaintFrame();
        const gaps: number[] = [];
        let mostPlayers = 0;
        let last = await window.cmuxPaintFrame();
        const frame = async (drive: () => void) => {
          const time = await window.cmuxPaintFrame(drive);
          gaps.push(time - last);
          last = time;
          mostPlayers = Math.max(mostPlayers, node.querySelectorAll("video").length);
        };
        for (let pass = 0; pass < 3; pass++) {
          // Up from the latest message to the top, then back down.
          for (let guard = 0; guard < 2000 && node.scrollTop > 0; guard++)
            await frame(() => (node.scrollTop = Math.max(0, node.scrollTop - step)));
          for (let guard = 0; guard < 2000 && node.scrollTop + node.clientHeight < node.scrollHeight - 1; guard++)
            await frame(() => (node.scrollTop += step));
        }
        const sorted = [...gaps].sort((a, b) => a - b);
        const pick = (share: number) => sorted[Math.min(sorted.length - 1, Math.floor(share * sorted.length))]!;
        return {
          frames: gaps.length,
          p50: Math.round(pick(0.5) * 10) / 10,
          p95: Math.round(pick(0.95) * 10) / 10,
          max: Math.round(sorted.at(-1)! * 10) / 10,
          long: gaps.filter((gap) => gap > 50).length,
          mostPlayers,
          players: node.querySelectorAll("video").length,
          rows: node.querySelectorAll(".acpmux-row").length,
        };
      }, 48);
      console.log(`reply-video-scroll ${name} ${JSON.stringify(report)}`);
      expect(report.frames).toBeGreaterThan(100);
      // Lazy: the players mounted at once are the few near the view, never all ten.
      expect(report.mostPlayers).toBeLessThan(VIDEOS);
      // Loose: a frame in twenty may take up to four 60 Hz frames on a shared VM.
      expect(report.p95).toBeLessThan(67);
      await page.close();
    });
});

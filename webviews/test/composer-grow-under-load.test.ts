// cmux-web-test-timeout: 300
// l10n-allow-file: typed fixture text, not shipped UI.
// Leo, 2026-12-08 (ask-d6ce8760ec): "shift entering in the composer the composer growing animation
// loses frames under load and the scroll thumb flickers intermittently".
//
// The field's growth (composer/fieldGrowth.ts) animates its height on the main thread while the
// transcript's rows ride the same curve as a translate (VirtualTranscript `grew`), which the
// compositor plays on its own. With the main thread held, the rows go home on time while the field's
// top edge waits for the next frame the page gets to draw, then lands in a step: the rows and the
// composer part, and the composer jumps. Under load the growth lands in the frame its edit draws
// instead (one step for the field and the rows together); with frames coming steadily it still moves.
//
// Every painted frame from Shift-Return until the field rests is read, in Chromium and WebKit, with
// frames coming steadily and with the main thread held in every frame:
// - jank: no painted frame shows the field mid-flight (between its start and end heights);
// - light: the growth still moves (some frame mid-flight);
// - both: the prompt field never draws its thumb while its text fits (the thumb rule, scrollers.ts
//   `thumbShown`: scrolling, not settling, and content past the box).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { COMPOSER_MD_FIELD } from "../src/agent-session/acpmux/composerSelectors";
import { FOLD_DROP_MS } from "../src/agent-session/acpmux/conversation/fold";

type Frame = {
  at: number;
  height: number;
  moving: boolean;
  overflow: number;
  scrolling: boolean;
  settling: boolean;
  gap: number;
};

await requireBrowserLane("composer-grow-under-load.test.ts", async () => {
  setDefaultTimeout(280_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip("composer-grow-under-load", engine[0], engine[1])) engines.push(engine);
  if (engines.length === 0) return;

  const ENTRY = "agent-pane.transcript-composer-grow";
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
    await warmGalleryFrame(vite, ENTRY, {
      browser: browsers.get("chromium") ?? browsers.get("webkit"),
      params: { variant: "bottom-one-line" },
    });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  const open = async (browser: Browser) => {
    const page = await browser.newPage({ viewport: { width: 640, height: 560 }, deviceScaleFactor: 1 });
    await installPaintedFrames(page);
    const port = (vite.httpServer!.address() as { port: number }).port;
    await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: "bottom-one-line" })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    await page.evaluate(() => document.fonts.ready);
    await page.waitForSelector(".acpmux-scroll .acpmux-row");
    await page.locator(`${COMPOSER_MD_FIELD} .ProseMirror`).click();
    await page.keyboard.press("Control+End");
    await page.evaluate(async () => {
      for (let i = 0; i < 20; i++) await window.cmuxPaintFrame();
    });
    return page;
  };

  /// Holds the main thread JANK_MS in every frame's callbacks, as a page under heavy load does.
  const JANK_MS = FOLD_DROP_MS + 50;
  const jank = (page: Page, on: boolean) =>
    page.evaluate(
      ({ on, ms }) => {
        const scope = window as unknown as { stopJank?: () => void };
        scope.stopJank?.();
        if (!on) return;
        let running = true;
        const hold = () => {
          if (!running) return;
          const until = performance.now() + ms;
          while (performance.now() < until) {}
          // raf-read: none; this only holds the main thread in each frame's callbacks (the load).
          requestAnimationFrame(hold);
        };
        // raf-read: as above.
        requestAnimationFrame(hold);
        scope.stopJank = () => (running = false);
      },
      { on, ms: JANK_MS },
    );

  const watch = (page: Page, selector: string) =>
    page.evaluate((selector) => {
      const own = window as unknown as { __frames: Frame[]; __stop: () => void };
      own.__frames = [];
      own.__stop = window.cmuxAfterPaint((at) => {
        const field = document.querySelector<HTMLElement>(selector)!;
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
        const rows = document.querySelectorAll<HTMLElement>(".acpmux-scroll .acpmux-row");
        const last = rows[rows.length - 1]!;
        own.__frames.push({
          at,
          height: Math.round(field.getBoundingClientRect().height * 10) / 10,
          moving: field.getAnimations().some((animation) => animation.playState === "running"),
          overflow: field.scrollHeight - field.clientHeight,
          scrolling: field.hasAttribute("data-cmux-scrolling"),
          settling: field.hasAttribute("data-cmux-scroller-settling"),
          gap: Math.round((box.getBoundingClientRect().top - last.getBoundingClientRect().bottom) * 10) / 10,
        });
      });
    }, selector);
  const collect = (page: Page) =>
    page.evaluate(async () => {
      for (let i = 0; i < 12; i++) await window.cmuxPaintFrame();
      const own = window as unknown as { __frames: Frame[]; __stop: () => void };
      own.__stop();
      return own.__frames;
    });

  for (const [engine] of engines)
    for (const load of ["light", "jank"] as const)
      test(`${engine} ${load}: Shift-Return grows the composer in step with its rows, no thumb`, async () => {
        const page = await open(browsers.get(engine)!);
        try {
          const before = await page.evaluate(
            (selector) => document.querySelector<HTMLElement>(selector)!.getBoundingClientRect().height,
            COMPOSER_MD_FIELD,
          );
          if (load === "jank") {
            await jank(page, true);
            await page.evaluate(async () => {
              for (let i = 0; i < 4; i++) await window.cmuxPaintFrame();
            });
          }
          await watch(page, COMPOSER_MD_FIELD);
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type("x");
          const frames = await collect(page);
          await jank(page, false);
          const after = frames.at(-1)!.height;
          const mid = frames.filter(
            (frame) => frame.height > Math.min(before, after) + 0.5 && frame.height < Math.max(before, after) - 0.5,
          );
          const thumb = frames.filter((frame) => frame.scrolling && !frame.settling && frame.overflow > 0);
          const gaps = frames.map((frame) => frame.gap);
          console.log(
            `UNDER-LOAD ${engine} ${load} before=${before} after=${after} mid=${mid.length} thumb=${thumb.length} gaps=${Math.min(...gaps)}..${Math.max(...gaps)} frames=${JSON.stringify(frames)}`,
          );
          expect(after).toBeGreaterThan(before + 5);
          expect({ engine, load, thumb }).toEqual({ engine, load, thumb: [] });
          if (load === "jank") expect({ engine, load, mid: mid.length }).toEqual({ engine, load, mid: 0 });
          else expect(mid.length).toBeGreaterThan(0);
          // The last message keeps its gap over the composer on every frame (main-thread reads).
          expect(Math.max(...gaps) - Math.min(...gaps)).toBeLessThanOrEqual(1);
        } finally {
          await page.close();
        }
      });
});

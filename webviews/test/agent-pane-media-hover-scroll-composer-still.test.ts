// cmux-web-test-timeout: 300
// Resting the pointer on a screenshot's preview and scrolling the transcript under it leaves the
// composer still: no React render, no new node and no attribute rewrite inside it (Leo, 2026-11-08:
// "when I was hovering over a preview of a screenshot or whatever and then scrolling, I was getting
// these rapid flickers, re-renders of the composer area").
//
// The real pane (`?mock`) over the `media` fixture (mediaFixture.ts): every turn's tool returns a
// screenshot whose thumbnail opens a larger preview on hover (ToolVisualPreview.tsx). With a draft in
// the focused prompt, the pointer rests on a thumbnail until its preview opens, then the wheel
// scrolls the transcript up a frame at a time and back, the pointer still. The preview card stayed
// open through the scroll and followed its thumbnail, so it rode down over the composer, where the
// page's in-place blur and the App's glass under a card (ui/glass/hostGlass.ts, seeThroughBlur.ts)
// redrew the composer's area each frame; in this headless page it also slid under the resting
// pointer and took the wheel, so the transcript stopped scrolling.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { installPaintedFrames } from "./support/paintedFrames";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-media-hover-scroll-composer-still.test.ts", async () => {
  setDefaultTimeout(280_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/?mock");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /// Wheel steps each way, one per frame as a trackpad's, and how far each goes.
  const FRAMES = 60;
  const STEP = 10;
  /// The pane's own perf.ts, as the dev server serves it to the page (the module the composer counts
  /// its renders on, not a copy): a path in a variable, so the test's own build does not resolve it.
  const PERF_MODULE = "/perf.ts";

  test("hovering a screenshot preview and scrolling leaves the composer still and uncovered", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await installPaintedFrames(page);
    await page.goto(`http://127.0.0.1:${port}/?mock`);
    await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
    const seeded = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug.seedRows(120, "media"))) as Record<
      string,
      any
    >;
    expect(seeded.rows).toBeGreaterThan(100);
    // The person is writing a prompt, as Leo was (dictating into it).
    const prompt = page.locator("form.acpmux-composer [contenteditable=true]");
    await prompt.click();
    await page.keyboard.type("about the screenshot");
    // The last turn's steps open, so its screenshot's thumbnail shows beside its row.
    await page.locator(".acpmux-worked button").last().click();
    await prompt.click();
    const thumb = await page.waitForFunction(
      () => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        if (!scroller) return null;
        const box = scroller.getBoundingClientRect();
        // One with the composer's room below it, so the scroll can carry it down toward the composer.
        const rect = [...document.querySelectorAll<HTMLElement>(".cv-tool-visual")]
          .map((element) => element.getBoundingClientRect())
          .find((each) => each.width > 0 && each.top > box.top + 20 && each.bottom < box.bottom - 150);
        return rect ? { x: rect.left + rect.width / 2, y: rect.top + 8 } : null;
      },
      null,
      { timeout: 30_000 },
    );
    const at = (await thumb.jsonValue()) as { x: number; y: number };
    await page.mouse.move(at.x - 40, at.y);
    await page.mouse.move(at.x, at.y, { steps: 4 });
    await page.waitForSelector(".cv-tool-visual-card", { timeout: 10_000 });
    // From here: the composer's renders (perf.ts, Composer.tsx counts each), its form's node, and
    // every node or attribute change inside it.
    await page.evaluate(async (perfModule) => {
      const { acpmuxPerf } = await import(perfModule);
      acpmuxPerf.enable();
      acpmuxPerf.resetRenders();
      const form = document.querySelector("form.acpmux-composer")!;
      const watch = { form, mutations: 0, top: document.querySelector(".acpmux-scroll")!.scrollTop };
      new MutationObserver((records) => (watch.mutations += records.length)).observe(form, {
        subtree: true,
        childList: true,
        attributes: true,
        characterData: true,
      });
      (window as any).__composerWatch = watch;
    }, PERF_MODULE);
    // Each frame: whether a hover card shows, whether it lies over the composer, and how far the
    // transcript has scrolled.
    const frames: { card: boolean; overComposer: boolean; scrolled: number }[] = [];
    for (const direction of [-1, 1])
      for (let index = 0; index < FRAMES; index += 1) {
        await page.mouse.wheel(0, direction * STEP);
        frames.push(
          await page.evaluate(async () => {
            await window.cmuxPaintFrame();
            const form = document.querySelector("form.acpmux-composer")!.getBoundingClientRect();
            // A card closing (Base UI's data-ending-style, its 80 ms fade) is on its way out.
            const cards = [...document.querySelectorAll(".ui-tooltip.ui-card:not([data-ending-style])")]
              .map((card) => card.getBoundingClientRect())
              .filter((rect) => rect.width > 0 && rect.height > 0);
            const top = document.querySelector(".acpmux-scroll")!.scrollTop;
            return {
              card: cards.length > 0,
              overComposer: cards.some((rect) => rect.bottom > form.top && rect.top < form.bottom),
              scrolled: Math.abs((window as any).__composerWatch.top - top),
            };
          }),
        );
      }
    // Two more painted frames, so the last step's renders and mutations are in.
    await page.evaluate(async () => {
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
    });
    const watched = await page.evaluate(async (perfModule) => {
      const { acpmuxPerf } = await import(perfModule);
      const watch = (window as any).__composerWatch;
      return {
        composer_renders: (acpmuxPerf.renders.get("composer") ?? 0) as number,
        same_form: document.querySelector("form.acpmux-composer") === watch.form,
        composer_mutations: watch.mutations as number,
      };
    }, PERF_MODULE);
    await page.close();
    const report = {
      frames: frames.length,
      ...watched,
      card_frames: frames.filter((frame) => frame.card).length,
      card_over_composer_frames: frames.filter((frame) => frame.overComposer).length,
      scrolled_up_px: Math.max(...frames.slice(0, FRAMES).map((frame) => frame.scrolled)),
    };
    console.log(`MEDIA-HOVER-SCROLL ${JSON.stringify(report)}`);
    expect(report.same_form, "the composer's form was replaced").toBe(true);
    expect(report.composer_renders, `composer renders over ${frames.length} scroll frames`).toBe(0);
    expect(report.composer_mutations, "nodes or attributes changed inside the composer").toBe(0);
    // The transcript's own wheel glide eases each step in, so the view trails the wheel; on base the
    // card under the pointer took the wheel after 20 px.
    // The reader's scroll puts the preview away at its first step: it never rides its thumbnail
    // down over the composer, and never slides under the resting pointer to take the wheel.
    expect(report.card_over_composer_frames, "frames with a hover card over the composer").toBe(0);
    expect(report.card_frames, "frames a hover card stayed open while scrolling").toBe(0);
    expect(report.scrolled_up_px, "how far the wheel scrolled the transcript up").toBeGreaterThan(FRAMES * STEP * 0.5);
  });
});

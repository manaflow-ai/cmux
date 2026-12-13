// cmux-web-test-timeout: 300
// l10n-allow-file: test fixture prompts, not shipped UI.
// The composer's thumb shows only when it is relevant: while the draft scrolls (or the pointer is on
// its lane), then it fades, as Claude desktop's does (Leo 2026-11-22: "the thumb only appears when
// it's relevant INSTEAD OF ALWAYS SHOWING UP LIKE ..."). The prompt
// (.acpmux-md-field) is the transcript's shown scroller (SHOWN_SCROLLER_ATTRIBUTE, scrollers.ts) with
// the minimal scroller's inset track: a thin thumb on no track, hidden at rest under the agent pane's
// scrollbar fade through typing pauses, blur, focus and the pointer leaving, shown after a scroll,
// and its thin lane reserved on every frame so the draft never rewraps.
//
// Before (Leo 2026-10-21, superseded): the thumb stayed drawn the whole time the draft overflowed.
// Before that: WebKit's overlay scroller, which headless engines draw as a wide classic bar or not
// at all, never the thin one this checks for.
//
// The pane's dev entry with its browser host, talking JSON-RPC to a stand-in acpmux
// (support/papercutChat.ts). Real Chromium (scrollbars on: headless hides them by default) and
// WebKit (the app's engine); CI fails the file when it cannot launch them (requireBrowserLane).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/composer-persistent-scrollbar.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { PNG } from "pngjs";
import { papercutPane } from "./support/papercutChat";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";

await requireBrowserLane("composer-persistent-scrollbar.test.ts", async () => {
  setDefaultTimeout(300_000);
  /// The page's frame record (`record`, `recorded`).
  type Recording = Window & { __composerBars?: { bar: number; overflow: number }[]; __stopComposerBars?: () => void };
  const launchers: [string, () => Promise<Browser>][] = [];
  // Fails where the lane is required, skips the engine where it cannot launch (probeEngineOrSkip).
  if (await probeEngineOrSkip("composer-persistent-scrollbar.test.ts (chromium)", "chromium", chromium))
    launchers.push(["chromium", () => chromium.launch({ headless: true, ignoreDefaultArgs: ["--hide-scrollbars"] })]);
  if (await probeEngineOrSkip("composer-persistent-scrollbar.test.ts (webkit)", "webkit", webkit))
    launchers.push(["webkit", () => webkit.launch({ headless: true })]);
  const browsers = new Map<string, Browser>();
  let current: Browser | undefined;
  let pane: Awaited<ReturnType<typeof papercutPane>> | undefined;
  beforeAll(async () => {
    for (const [name, launch] of launchers) browsers.set(name, await launch());
    pane = await papercutPane(() => current!, { turns: 4, running: false });
    // The first load can run Vite's dependency optimizer and reload mid-compile.
    current = browsers.values().next().value;
    await (await pane.open()).close();
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await pane?.close();
  });

  const FIELD = ".acpmux-composer-prompt";
  const EDITABLE = COMPOSER_EDITOR;
  /// The thin scroller's widest lane; WebKit's and Chromium's classic bars are 15 px.
  const THIN = 10;

  const painted = (page: Page, count: number) =>
    page.evaluate(async (count) => {
      for (let left = count; left > 0; left--) await window.cmuxPaintFrame();
    }, count);

  /// Lets `ms` of wall time pass, frames painting all along.
  const idle = (page: Page, ms: number) =>
    // fixed-wait: the behavior is what an idle scroller does over time (an overlay scroller fades
    // out about a second after its last scroll); the frame record runs through the wait.
    page.waitForTimeout(ms);

  /// Records the prompt's scrollbar lane and how far its draft overflows, after every painted frame.
  const record = (page: Page) =>
    page.evaluate((selector) => {
      const bars: { bar: number; overflow: number }[] = [];
      const page = window as Recording;
      page.__composerBars = bars;
      page.__stopComposerBars = window.cmuxAfterPaint(() => {
        const field = document.querySelector<HTMLElement>(selector)!;
        const style = getComputedStyle(field);
        const borders = parseFloat(style.borderLeftWidth) + parseFloat(style.borderRightWidth);
        bars.push({
          bar: Math.round(field.offsetWidth - field.clientWidth - borders),
          overflow: field.scrollHeight - field.clientHeight,
        });
      });
    }, FIELD);
  const recorded = (page: Page) =>
    page.evaluate(() => {
      const page = window as Recording;
      page.__stopComposerBars?.();
      return page.__composerBars ?? [];
    });

  /// Waits for every finite animation on the page (the prompt's growth to fit a paste, the Send
  /// button's and the thread's moves) to finish, then two painted frames, so the probe measures the
  /// box and captures its lane at the same settled place. Mid-growth the prompt's top moves between
  /// the measure and the capture, so the capture's top rows miss the track (Chromium, run
  /// 43363927828). Looping animations (a spinner) never end and never move the prompt.
  const settled = (page: Page) =>
    page.evaluate(async () => {
      const finite = () =>
        document.getAnimations().filter((animation) => {
          const end = animation.effect?.getComputedTiming().endTime;
          return animation.playState === "running" && typeof end === "number" && Number.isFinite(end);
        });
      const deadline = performance.now() + 10_000;
      for (let running = finite(); running.length > 0; running = finite()) {
        if (performance.now() > deadline)
          throw new Error(
            `composer still moving after 10 s: ${running.map((animation) => animation.id || animation.constructor.name).join(", ")}`,
          );
        await Promise.all(running.map((animation) => animation.finished.catch(() => undefined)));
      }
      for (let left = 2; left > 0; left--) await window.cmuxPaintFrame();
    });

  /// Whether the prompt's scrollbar lane shows a thumb as the page draws it: some rows of the lane
  /// differ from the field's padding beside it (a thumb), and some do not (no track). Since #24498
  /// the prompt runs to the box's right edge, so only the lane's rows below the box's rounded top
  /// corner (its rim) and above the mic and Send (where the track stops) can show a thumb.
  async function thumb(page: Page) {
    await settled(page);
    const box = await page.evaluate((selector) => {
      const field = document.querySelector<HTMLElement>(selector)!;
      const rect = field.getBoundingClientRect();
      const style = getComputedStyle(field);
      const borders = parseFloat(style.borderLeftWidth) + parseFloat(style.borderRightWidth);
      const actions = document.querySelector(".acpmux-composer-actions")?.getBoundingClientRect();
      const track = getComputedStyle(field, "::-webkit-scrollbar-track");
      // Codex reserves space after its track before the footer; those empty rows are not track ink.
      const trackBottom = rect.bottom - (parseFloat(track.marginBottom) || 0);
      const bottom = actions && actions.height > 0 ? Math.min(trackBottom, actions.top) : trackBottom;
      // The nearest rounded box around the prompt: its corner's rows are the rim, not the lane.
      let corner = 0;
      for (let node = field.parentElement; node && !corner; node = node.parentElement) {
        const box = node.getBoundingClientRect();
        if (Math.abs(box.right - rect.right) > 2) continue;
        corner = Math.max(0, box.top + parseFloat(getComputedStyle(node).borderTopRightRadius) - rect.top);
      }
      // The track also starts its own inset below the prompt's top (scrollers.ts MINIMAL_SCROLLER_CSS).
      const trackTop = rect.top + (parseFloat(track.marginTop) || 0);
      const top = Math.max(rect.top + Math.ceil(corner), Math.ceil(trackTop));
      return {
        right: rect.right - parseFloat(style.borderRightWidth),
        top,
        height: Math.max(0, bottom - top),
        bar: Math.round(field.offsetWidth - field.clientWidth - borders),
      };
    }, FIELD);
    if (box.bar <= 0 || box.height < 1) return { bar: box.bar, thumb: false, track: false };
    const shot = await page.screenshot({
      clip: { x: box.right - box.bar - 4, y: box.top, width: box.bar + 4, height: Math.floor(box.height) },
    });
    const png = PNG.sync.read(shot);
    const at = (x: number, y: number) => {
      const index = (y * png.width + x) * 4;
      return [png.data[index]!, png.data[index + 1]!, png.data[index + 2]!];
    };
    // Codex's field reaches the glass card edge: its outermost CSS pixel is the card's rim,
    // not the scrollbar track. Keep the lane's interior, at the capture's device scale.
    const end = png.width - Math.ceil(png.width / (box.bar + 4));
    let drawn = 0;
    for (let y = 0; y < png.height; y++) {
      const beside = at(1, y);
      for (let x = 4; x < end; x++) {
        const pixel = at(x, y);
        if (
          Math.abs(pixel[0]! - beside[0]!) + Math.abs(pixel[1]! - beside[1]!) + Math.abs(pixel[2]! - beside[2]!) >
          24
        ) {
          drawn++;
          break;
        }
      }
    }
    return { bar: box.bar, thumb: drawn >= 8, track: drawn > png.height - 8 };
  }

  /// Pastes `lines` long lines into the prompt, as the clipboard would (under 3,500 words and
  /// 20,000 characters, so it lands as text, not a Pasted text chip, pastedText.ts).
  async function paste(page: Page, lines: number) {
    await page.locator(EDITABLE).click();
    await page.evaluate(
      ({ selector, count }) => {
        const data = new DataTransfer();
        const lines = Array.from(
          { length: count },
          (_, i) => `draft line ${i + 1}: keep the retry rules and the tests in sync with the docs, and say why.`,
        );
        data.setData("text/plain", lines.join("\n"));
        document
          .querySelector(selector)!
          .dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
      },
      { selector: EDITABLE, count: lines },
    );
    await page.waitForFunction(({ selector, last }) => document.querySelector(selector)?.textContent?.includes(last), {
      selector: EDITABLE,
      last: `draft line ${lines}:`,
    });
    await painted(page, 3);
  }

  for (const [name] of launchers) {
    describe(name, () => {
      test("the thumb probe ignores the card rim and rejects an opaque track", async () => {
        current = browsers.get(name);
        // The opaque track is in place before the page draws its first scrollbar: neither engine
        // restyles a custom scrollbar that is already drawn when a sheet or an attribute changes it
        // (WebKit kept the clear track in 8 of 10 runs on Linux, Chromium in 3 of 10, run 43366591995),
        // so a page that adds the rule late tests the engine's repaint, not the probe.
        const OPAQUE =
          ":root .acpmux-composer-prompt::-webkit-scrollbar-track { background: rgb(255, 0, 255) !important; }";
        for (const opaque of [false, true]) {
          const page = await pane!.open(undefined, async (page) => {
            if (opaque)
              await page.addInitScript((css) => {
                const sheet = new CSSStyleSheet();
                sheet.replaceSync(css);
                document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
              }, OPAQUE);
          });
          try {
            await paste(page, 20);
            // Drawn as it scrolls: the mark stays until a real scroll's timer clears it.
            await page.evaluate(
              (selector) => document.querySelector(selector)!.setAttribute("data-cmux-scrolling", ""),
              FIELD,
            );
            await painted(page, 12);
            const probed = await thumb(page);
            expect(probed).toMatchObject({ thumb: true, track: opaque });
          } finally {
            await page.close();
          }
        }
      });

      // Under the agent pane's scrollbar fade (`data-cmux-scroller-fade`, always on in the pane).
      test("an overflowing draft's thumb is hidden at rest (typing, idle, blur, focus, pointer leave), shows after a scroll, and its lane stays on every frame", async () => {
        current = browsers.get(name);
        const page = await pane!.open();
        await page.evaluate(() => document.documentElement.setAttribute("data-cmux-scroller-fade", ""));
        await paste(page, 20);

        const seen: Record<string, Awaited<ReturnType<typeof thumb>>> = {};
        await record(page);
        // Typing at the end of the draft, then a pause past the scroll mark (800 ms) and its fade.
        await page.keyboard.type(" and one more thing", { delay: 25 });
        await painted(page, 3);
        await idle(page, 1500);
        seen.typed = await thumb(page);
        for (const at of [2000, 2500]) {
          await idle(page, 500);
          seen[`idle ${at}ms`] = await thumb(page);
        }
        // Focus leaves the prompt.
        await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
        await painted(page, 3);
        await idle(page, 1200);
        seen.blurred = await thumb(page);
        // Focus comes back.
        await page.locator(EDITABLE).focus();
        await painted(page, 3);
        await idle(page, 1200);
        seen.focused = await thumb(page);
        // The pointer crosses the prompt and leaves it.
        const box = (await page.locator(FIELD).boundingBox())!;
        await page.mouse.move(box.x + box.width / 3, box.y + box.height / 2);
        await painted(page, 3);
        await page.mouse.move(4, 4);
        await painted(page, 3);
        await idle(page, 1200);
        seen.left = await thumb(page);
        // A wheel over the draft scrolls it: the thumb shows, then fades once it rests.
        await page.mouse.move(box.x + box.width / 3, box.y + box.height / 2);
        await page.mouse.wheel(0, -120);
        await painted(page, 12);
        const scrolled = await thumb(page);
        await page.mouse.move(4, 4);
        await idle(page, 1500);
        const rested = await thumb(page);
        const frames = await recorded(page);

        console.log(
          `${name}: ${frames.length} frames, lane widths ${[...new Set(frames.map((frame) => frame.bar))].join(",")}`,
        );
        expect(frames.length).toBeGreaterThan(30);
        // Every frame: the draft overflows, and the lane is there and thin.
        const bad = frames.filter((frame) => !(frame.overflow > 0 && frame.bar > 0 && frame.bar <= THIN));
        expect({ badFrames: bad.length, first: JSON.stringify(bad[0] ?? null) }).toEqual({
          badFrames: 0,
          first: "null",
        });
        // At rest: no thumb, on no track.
        for (const [phase, sample] of Object.entries(seen))
          expect({ phase, ...sample }).toEqual({ phase, bar: sample.bar, thumb: false, track: false });
        expect({ phase: "scrolled", ...scrolled }).toEqual({
          phase: "scrolled",
          bar: scrolled.bar,
          thumb: true,
          track: false,
        });
        expect({ phase: "rested", ...rested }).toEqual({
          phase: "rested",
          bar: rested.bar,
          thumb: false,
          track: false,
        });

        // Cut back to a draft that fits: no thumb on any frame. The thin lane stays reserved and
        // empty (overflow-y: scroll), so the draft never rewraps as it starts or stops overflowing.
        await page.locator(EDITABLE).click();
        await page.keyboard.press("ControlOrMeta+A");
        await page.keyboard.type("short again");
        await painted(page, 3);
        await record(page);
        await painted(page, 20);
        await idle(page, 1200);
        const fits = await recorded(page);
        expect(fits.length).toBeGreaterThan(10);
        expect(fits.filter((frame) => frame.overflow > 0 || frame.bar > THIN)).toEqual([]);
        const fitted = await thumb(page);
        expect(fitted).toEqual({ bar: fitted.bar, thumb: false, track: false });
        await page.close();
      });
    });
  }
});

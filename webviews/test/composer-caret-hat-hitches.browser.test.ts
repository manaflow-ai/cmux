// cmux-web-test-timeout: 300
// l10n-allow-file: typed fixture text, not shipped UI.
// Regression for Leo, 2026-12-18: "the composer still has some hitches on its caret and sometimes
// text and the composer hat!"
//
// Drives `aaaa` -> Shift+Enter x3 (1, 2, 3 trailing blank lines) -> Backspace x3 -> rapid
// mid-motion Shift+Enter / Backspace reversals in the crown-hat composer (`agent-pane.composer-hat-crown`)
// across both Chromium and WebKit, reading every painted frame via `window.cmuxAfterPaint`.
//
// Asserts:
// - Zero `ResizeObserver loop` page errors (WebKit previously threw `ResizeObserver loop completed
//   with undelivered notifications.` when Shift+Enter deferred field growth into `restObserver`).
// - Caret stays inside the field visible text box and never overlaps `+` or trailing action controls
//   across 1, 2, and 3 trailing empty lines.
// - `aaaa` text has zero horizontal jump (`<= 0.5 px`), `field.scrollTop` stays `0` during uncapped
//   growth (paired main-thread subpixel `top` on `.acpmux-md-root`), and text/caret have zero vertical
//   scroll-quantization bounce (`<= 0.5 px`) during each `Shift+Enter` growth.
// - The attached crown composer hat stays locked flush (`|hatBottom - boxTop - restingGap| <= 0.5 px`)
//   and moves monotonically with zero snap-back reversal during each grow/shrink step.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

type FrameSample = {
  phase: string;
  paragraphs: number;
  boxTop: number;
  boxHeight: number;
  hatTop: number;
  hatBottom: number;
  gap: number;
  scrollTop: number;
  plusRight: number;
  actionsLeft: number;
  visTop: number;
  visBottom: number;
  textLeft: number | null;
  textTop: number | null;
  caretLeft: number | null;
  caretRight: number | null;
  caretTop: number | null;
  caretBottom: number | null;
};

type ProbeWindow = Window & {
  __hitchProbe?: {
    phase: string;
    active: boolean;
    frames: FrameSample[];
  };
};

await requireBrowserLane("composer-caret-hat-hitches.browser.test.ts", async () => {
  setDefaultTimeout(280_000);
  const ENTRY = "agent-pane.composer-hat-crown";
  const ENTRY_PATH = "src/agent-session/acpmux/subagents/ComposerHatCrown.gallery.ts";
  const VARIANT = "mixed-closed";
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();

  beforeAll(async () => {
    server = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await server.listen();
    for (const [name, engine] of [
      ["chromium", chromium],
      ["webkit", webkit],
    ] as const) {
      browsers.set(name, await engine.launch({ headless: true }));
    }
    await warmGalleryFrame(server, ENTRY, {
      browser: browsers.get("webkit")!,
      params: { entryPath: ENTRY_PATH, variant: VARIANT, width: 760 },
    });
  }, 180_000);

  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await server?.close();
  });

  const openStage = async (browser: Browser): Promise<{ page: Page; pageErrors: string[] }> => {
    const port = (server!.httpServer!.address() as { port: number }).port;
    const url = `http://127.0.0.1:${port}${galleryFrame(ENTRY, {
      entryPath: ENTRY_PATH,
      variant: VARIANT,
      width: 760,
    })}`;
    let lastError: unknown;
    for (let attempt = 0; attempt < 5; attempt++) {
      const page = await browser.newPage({ viewport: { width: 760, height: 520 }, deviceScaleFactor: 2 });
      const pageErrors: string[] = [];
      page.on("pageerror", (error) => pageErrors.push(error.message));
      try {
        await installPaintedFrames(page);
        await page.goto(url, { waitUntil: "domcontentloaded", timeout: 60_000 });
        await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryReady), undefined, {
          timeout: 60_000,
        });
        const ready = await page.evaluate(() => document.documentElement.dataset.galleryReady);
        if (ready !== "1") {
          const message = await page.evaluate(() => document.body.textContent ?? "");
          throw new Error(`gallery stage did not mount: ${message}`);
        }
        await page.waitForSelector(".acpmux-running-tray[data-crown]");
        await page.waitForSelector(".acpmux-composer-box .ProseMirror");
        return { page, pageErrors };
      } catch (error) {
        lastError = error;
        await page.close();
      }
    }
    throw lastError;
  };

  /** Waits for running finite animations on the composer to settle, then a few painted frames. */
  const waitSettled = async (page: Page, extraFrames = 4) => {
    await page.waitForFunction(
      () => {
        const field = document.querySelector(".acpmux-md-field");
        if (!field) return true;
        return document.getAnimations().every((animation) => {
          const target = (animation.effect as KeyframeEffect | null)?.target;
          if (!(target instanceof Element) || !field.contains(target)) return true;
          const end = animation.effect?.getComputedTiming().endTime;
          return typeof end !== "number" || !Number.isFinite(end) || animation.playState !== "running";
        });
      },
      undefined,
      { timeout: 10_000 },
    );
    for (let i = 0; i < extraFrames; i++) await page.evaluate(() => window.cmuxPaintFrame());
  };

  const setPhase = (page: Page, phase: string) =>
    page.evaluate((name) => {
      const probe = (window as ProbeWindow).__hitchProbe;
      if (probe) probe.phase = name;
    }, phase);

  for (const engine of ["chromium", "webkit"] as const) {
    test(`${engine}: caret, text, and crown hat have zero hitches across 1-line <-> multi-line transitions`, async () => {
      const { page, pageErrors } = await openStage(browsers.get(engine)!);
      try {
        await page.locator(".acpmux-composer-box .ProseMirror").click();
        await page.keyboard.type("aaaa");
        await waitSettled(page);

        const restingGap = await page.evaluate(() => {
          const hat = document.querySelector<HTMLElement>(".acpmux-running-tray[data-crown]")!;
          const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
          return hat.getBoundingClientRect().bottom - box.getBoundingClientRect().top;
        });

        await page.evaluate(() => {
          const w = window as ProbeWindow;
          w.__hitchProbe = { phase: "rest", active: true, frames: [] };
          window.cmuxAfterPaint(() => {
            const probe = w.__hitchProbe;
            if (!probe?.active) return false;
            const hat = document.querySelector<HTMLElement>(".acpmux-running-tray[data-crown]");
            const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
            const field = document.querySelector<HTMLElement>(".acpmux-md-field");
            const md = document.querySelector<HTMLElement>(".acpmux-md");
            const plus = document.querySelector<HTMLElement>(".acpmux-composer-plus");
            const actions = document.querySelector<HTMLElement>(".acpmux-composer-actions");
            if (!hat || !box || !field || !md || !plus || !actions) return;

            const hatRect = hat.getBoundingClientRect();
            const boxRect = box.getBoundingClientRect();
            const fieldRect = field.getBoundingClientRect();
            const cs = getComputedStyle(field);
            const visTop = fieldRect.top + Number.parseFloat(cs.borderTopWidth) + Number.parseFloat(cs.paddingTop);
            const visBottom =
              fieldRect.bottom - Number.parseFloat(cs.borderBottomWidth) - Number.parseFloat(cs.paddingBottom);

            let textLeft: number | null = null;
            let textTop: number | null = null;
            const walker = document.createTreeWalker(md, NodeFilter.SHOW_TEXT);
            let node = walker.nextNode();
            while (node) {
              if (node.textContent?.trim()) {
                const range = document.createRange();
                range.selectNodeContents(node);
                const rect = range.getBoundingClientRect();
                if (rect.height > 0) {
                  textLeft = rect.left;
                  textTop = rect.top;
                  break;
                }
              }
              node = walker.nextNode();
            }

            let caretLeft: number | null = null;
            let caretRight: number | null = null;
            let caretTop: number | null = null;
            let caretBottom: number | null = null;
            const sel = document.getSelection();
            if (sel && sel.rangeCount > 0) {
              const range = sel.getRangeAt(0).cloneRange();
              range.collapse(true);
              let rect: DOMRect | undefined = range.getClientRects()[0];
              if (!rect || rect.height === 0) {
                const fallback = range.getBoundingClientRect();
                if (fallback.height > 0) rect = fallback;
              }
              if ((!rect || rect.height === 0) && range.startContainer instanceof Element) {
                const child = range.startContainer.childNodes[range.startOffset];
                const el = child instanceof Element ? child : range.startContainer;
                const r = el.getBoundingClientRect();
                if (r.height > 0) rect = r;
              }
              if (rect && rect.height > 0) {
                caretLeft = rect.left;
                caretRight = rect.right;
                caretTop = rect.top;
                caretBottom = rect.bottom;
              }
            }

            probe.frames.push({
              phase: probe.phase,
              paragraphs: md.querySelectorAll("p").length,
              boxTop: boxRect.top,
              boxHeight: boxRect.height,
              hatTop: hatRect.top,
              hatBottom: hatRect.bottom,
              gap: hatRect.bottom - boxRect.top,
              scrollTop: field.scrollTop,
              plusRight: plus.getBoundingClientRect().right,
              actionsLeft: actions.getBoundingClientRect().left,
              visTop,
              visBottom,
              textLeft,
              textTop,
              caretLeft,
              caretRight,
              caretTop,
              caretBottom,
            });
          });
        });

        await page.evaluate(() => window.cmuxPaintFrame());

        // Grow 1 -> 2 -> 3 -> 4 lines (1, 2, 3 trailing blank lines).
        for (const step of [1, 2, 3]) {
          await setPhase(page, `shift-enter-${step}`);
          await page.keyboard.press("Shift+Enter");
          await waitSettled(page, 3);
        }

        // Shrink 4 -> 3 -> 2 -> 1 line.
        for (const step of [1, 2, 3]) {
          await setPhase(page, `backspace-${step}`);
          await page.keyboard.press("Backspace");
          await waitSettled(page, 3);
        }

        // Rapid mid-motion reversals: press before the previous animation settles.
        await setPhase(page, "rapid-se-1");
        await page.keyboard.press("Shift+Enter");
        await page.evaluate(() => window.cmuxPaintFrame());
        await setPhase(page, "rapid-se-2");
        await page.keyboard.press("Shift+Enter");
        await page.evaluate(() => window.cmuxPaintFrame());
        await setPhase(page, "rapid-bs-1");
        await page.keyboard.press("Backspace");
        await page.evaluate(() => window.cmuxPaintFrame());
        await setPhase(page, "rapid-bs-2");
        await page.keyboard.press("Backspace");
        await waitSettled(page, 4);

        const frames = await page.evaluate(() => {
          const probe = (window as ProbeWindow).__hitchProbe!;
          probe.active = false;
          return probe.frames;
        });

        expect(frames.length).toBeGreaterThan(10);
        const shiftSpreads = [1, 2, 3].map((step) => {
          const pf = frames.filter((frame) => frame.phase === `shift-enter-${step}` && frame.paragraphs === step + 1);
          const tt = pf.map((f) => f.textTop).filter((v): v is number => v !== null);
          const ct = pf.map((f) => f.caretTop).filter((v): v is number => v !== null);
          return {
            step,
            frames: pf.length,
            textSpread: tt.length > 1 ? Number((Math.max(...tt) - Math.min(...tt)).toFixed(3)) : 0,
            caretSpread: ct.length > 1 ? Number((Math.max(...ct) - Math.min(...ct)).toFixed(3)) : 0,
          };
        });
        console.log(
          `COMPOSER_HITCHES ${JSON.stringify({
            engine,
            frames: frames.length,
            pageErrors: pageErrors.length,
            maxGapDrift: Number(Math.max(...frames.map((f) => Math.abs(f.gap - restingGap))).toFixed(3)),
            maxScrollTop: Math.max(...frames.map((f) => f.scrollTop)),
            shiftSpreads,
          })}`,
        );

        // 1. Zero ResizeObserver loop or uncaught page errors.
        expect(pageErrors).toEqual([]);

        // 2. Crown hat stays locked flush to composer top edge in every painted frame.
        const maxGapDrift = Math.max(...frames.map((frame) => Math.abs(frame.gap - restingGap)));
        expect(maxGapDrift).toBeLessThanOrEqual(0.5);

        // 3. Uncapped growth never uses integer-quantized scrollTop.
        const maxScrollTop = Math.max(...frames.map((frame) => frame.scrollTop));
        expect(maxScrollTop).toBe(0);

        // 4. `aaaa` never shifts horizontally across 1-line <-> multi-line transitions.
        const textLefts = frames.map((frame) => frame.textLeft).filter((value): value is number => value !== null);
        expect(textLefts.length).toBeGreaterThan(0);
        const textLeftSpread = Math.max(...textLefts) - Math.min(...textLefts);
        expect(textLeftSpread).toBeLessThanOrEqual(0.5);

        // 5. Caret stays strictly inside the text column (never overlaps `+` or trailing actions)
        //    and never drops past the visible text box bottom across 1, 2, 3 trailing blank lines.
        for (const frame of frames) {
          if (frame.caretLeft !== null && frame.caretRight !== null) {
            expect(frame.caretLeft).toBeGreaterThanOrEqual(frame.plusRight - 0.5);
            expect(frame.caretRight).toBeLessThanOrEqual(frame.actionsLeft + 0.5);
          }
          if (frame.caretBottom !== null && frame.caretTop !== null) {
            expect(frame.caretBottom - frame.visBottom).toBeLessThanOrEqual(0.5);
            expect(frame.caretBottom).toBeGreaterThan(frame.visTop);
          }
        }

        // 6. During each Shift+Enter growth step, hat moves monotonically upward (never reverses/snaps)
        //    and `aaaa` + caret have zero vertical scrollTop bounce (`<= 0.5 px`).
        for (const step of [1, 2, 3]) {
          const phaseFrames = frames.filter(
            (frame) => frame.phase === `shift-enter-${step}` && frame.paragraphs === step + 1,
          );
          expect(phaseFrames.length).toBeGreaterThan(0);
          for (let i = 1; i < phaseFrames.length; i++) {
            expect(phaseFrames[i]!.hatTop).toBeLessThanOrEqual(phaseFrames[i - 1]!.hatTop + 0.5);
          }
          const phaseTextTops = phaseFrames
            .map((frame) => frame.textTop)
            .filter((value): value is number => value !== null);
          if (phaseTextTops.length > 1) {
            expect(Math.max(...phaseTextTops) - Math.min(...phaseTextTops)).toBeLessThanOrEqual(0.5);
          }
          const phaseCaretTops = phaseFrames
            .map((frame) => frame.caretTop)
            .filter((value): value is number => value !== null);
          if (phaseCaretTops.length > 1) {
            expect(Math.max(...phaseCaretTops) - Math.min(...phaseCaretTops)).toBeLessThanOrEqual(0.5);
          }
        }

        // 7. During each Backspace shrink step, hat moves monotonically downward (never reverses).
        for (const step of [1, 2, 3]) {
          const phaseFrames = frames.filter(
            (frame) => frame.phase === `backspace-${step}` && frame.paragraphs === 4 - step,
          );
          expect(phaseFrames.length).toBeGreaterThan(0);
          for (let i = 1; i < phaseFrames.length; i++) {
            expect(phaseFrames[i]!.hatTop).toBeGreaterThanOrEqual(phaseFrames[i - 1]!.hatTop - 0.5);
          }
        }
      } finally {
        await page.close();
      }
    });
  }
});

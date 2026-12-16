// Message and chip disclosure chevrons sit right after their label's words (Leo, 2026-11-03: "this
// how chatgpt does their chevrons"). Top-level tool-call disclosures trail their metadata. For
// Codex parity (Lucas, 2026-11-06) a closed chevron points right and an open one points down. A
// label cut with an ellipsis keeps message chevrons right after the visible words.
//
// Measured in Chromium over the transcript gallery scenes, at a wide and a narrow pane:
// - every message or chip chevron (an opened group's inner steps too, whose chevron shows on hover)
//   starts between MIN_GAP and MAX_GAP px after the right edge of the last visible words before it on its line
//   (never on the words: Leo, 2026-11-27, on a sender's chip and machine with the chevron touching
//   them, "these chevrons are too close dont we have any guidelines for these yet?";
//   docs/cmux-next/ui-guidelines.md);
// - a closed chevron's glyph is taller than wide (it points right), an open one's wider than tall
//   (it points down).
//
// CMUX_CHEVRON_LOG=1 logs every chevron measured.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { galleryStageServer, type GalleryStageServer } from "./support/galleryStageServer";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("transcript-chevron-after-label.test.ts", async () => {
  setDefaultTimeout(240_000);
  /** The farthest a chevron's glyph may start after its words, in CSS px. */
  const MAX_GAP = 8;
  /** The nearest a chevron's glyph may start after its words' ink: --grid-chevron-gap (docs/cmux-next/ui-guidelines.md). */
  const MIN_GAP = 4;
  /** The least a first-line preview may keep when it shows: room for an ellipsis and a letter, else it goes. */
  const MIN_PREVIEW = 24;
  /** The nearest a chevron may start to the chip (sender, recipient) it follows: docs/cmux-next/ui-guidelines.md's 8px floor. */
  const MIN_CHIP_GAP = 8;
  const LOG = process.env.CMUX_CHEVRON_LOG === "1";
  const SCENES: { entry: string; variant: string }[] = [
    { entry: "agent-pane.transcript-system-rows", variant: "leo-capture" },
    { entry: "agent-pane.received-messages", variant: "collapsed" },
    { entry: "agent-pane.received-messages", variant: "level-1" },
    { entry: "agent-pane.received-messages", variant: "level-2" },
    { entry: "agent-pane.transcript-spacing-table", variant: "shipped" },
    { entry: "agent-pane.transcript-spacing-table", variant: "peer-lines" },
    { entry: "agent-pane.transcript-chevron-after-label", variant: "chatgpt" },
    // Message rows on one line (Leo, 2026-11-03: "the weird chevron spacing thing"): a send with a
    // count, SendMessage rows to long names, a bot's received line and a received pair.
    { entry: "agent-pane.message-line-look", variant: "leo-capture" },
    { entry: "agent-pane.message-line-look", variant: "single" },
    // Shut-and-stacked and opened lines: the toggle holds no words, so the chevron follows the
    // sentence's last box, a link chip or bare words (a machine, "· and 7 more commands"); before
    // 2026-11-27 an opened one drew it on the last letter (docs/cmux-next/ui-guidelines.md).
    { entry: "agent-pane.message-line-look", variant: "stacked" },
    { entry: "agent-pane.message-line-look", variant: "opened" },
    // An opened lead thought: its own first line and its chevron right after it (cmux#27896 parked it
    // at the row's far edge).
    { entry: "agent-pane.claude-desktop-organization", variant: "shared" },
    // A received line with no first line on it: its chevron follows the sender's chip, closed and open
    // (Leo, 2026-11-27: "these chevrons are too close dont we have any guidelines for these yet?").
    { entry: "agent-pane.message-line-look", variant: "quiet" },
    { entry: "agent-pane.message-line-look", variant: "quiet-received-open" },
    // A sender on another machine names it after its name ("codex-lane · studio-mac"), closed and
    // open, default and quiet looks: the chevron follows the machine's name, not the chip (Leo, 2026-11-27, on
    // "· gcp-agent-lane-19⌄": "these chevrons are too close dont we have any guidelines for these yet?").
    { entry: "agent-pane.message-line-look", variant: "opened" },
    { entry: "agent-pane.message-line-look", variant: "quiet-sent-open" },
    { entry: "agent-pane.remote-sender", variant: "machine" },
    { entry: "agent-pane.remote-sender", variant: "machine-open" },
    { entry: "agent-pane.remote-sender", variant: "machine-open-quiet" },
    { entry: "agent-pane.remote-sender", variant: "machine-open-quiet-open" },
    // A squeezed first line: the preview that is left must hold an ellipsis and the glyph, or go.
    { entry: "agent-pane.incoming-message", variant: "files" },
  ];
  const WIDTHS = [760, 420, 240];

  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("transcript chevron after label", () => test("browser", () => {}));
    return;
  }
  const webviews = path.resolve(import.meta.dir, "..");
  let server: GalleryStageServer;
  let browser: Browser;

  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
    server = await galleryStageServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      warm: async (vite) => {
        for (const entry of new Set(SCENES.map((scene) => scene.entry)))
          await warmGalleryFrame(vite, entry, {
            browser,
            params: { variant: SCENES.find((scene) => scene.entry === entry)!.variant },
          });
      },
    });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  type Chevron = {
    row: string;
    gap: number | null;
    /** From the chip (a name's box) on its line to the glyph, when one stands before it. */
    chip: number | null;
    /** The width of the first-line preview on the chevron's line when it shows words, else null. */
    preview: number | null;
    /** Whether the words it follows are a trailing status or duration, not the label. */
    trail: boolean;
    /** Whether this is a top-level tool-call disclosure, which belongs at the row's trailing edge. */
    tool: boolean;
    width: number;
    height: number;
    edge: number;
    open: boolean;
  };
  /** Status and duration precede a top-level tool chevron and follow an inline chevron. */
  const TRAIL = ".cv-tool__trail, .cv-command__meta, .cv-agent-activity__trail, .cv-subagent-done__trail";

  const measure = (page: Page): Promise<Chevron[]> =>
    page.evaluate((TRAIL) => {
      const laidOut = (element: Element) => {
        const box = element.getBoundingClientRect();
        if (box.width === 0 || box.height === 0) return false;
        for (let node: Element | null = element; node; node = node.parentElement)
          if (getComputedStyle(node).display === "none") return false;
        return true;
      };
      const readable = (element: Element) => {
        for (let node: Element | null = element; node; node = node.parentElement) {
          const style = getComputedStyle(node);
          if (style.display === "none" || style.visibility === "hidden" || style.opacity === "0") return false;
        }
        return true;
      };
      /** The right edge `right` is clipped to by the clipping boxes between `from` and `top`. */
      const clipped = (from: Element, top: Element, right: number) => {
        let edge = right;
        for (let node: Element | null = from; node && node !== top.parentElement; node = node.parentElement) {
          const style = getComputedStyle(node);
          // A `display: contents` box draws nothing and clips nothing (a message line's sentence).
          if (style.display === "contents") continue;
          if (style.overflowX !== "visible" || style.textOverflow === "ellipsis")
            edge = Math.min(edge, node.getBoundingClientRect().right);
        }
        return edge;
      };
      /** The right edge of the last readable words before `glyph` on its line, inside `scope`. */
      const wordsEnd = (scope: Element, glyph: DOMRect, chevron: Element) => {
        const middle = (glyph.top + glyph.bottom) / 2;
        let end: number | null = null;
        let trail = false;
        const walker = document.createTreeWalker(scope, NodeFilter.SHOW_TEXT);
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          const parent = node.parentElement;
          if (!parent || !node.textContent?.trim() || chevron.contains(parent) || !readable(parent)) continue;
          const range = document.createRange();
          range.selectNodeContents(node);
          for (const rect of range.getClientRects()) {
            if (rect.width === 0 || rect.top > middle || rect.bottom < middle || rect.left >= glyph.left) continue;
            const right = clipped(parent, scope, rect.right);
            if (right <= glyph.left + 1 && (end === null || right > end)) {
              end = right;
              trail = parent.closest(TRAIL) !== null;
            }
          }
        }
        return end === null ? null : { end, trail };
      };
      const out: Chevron[] = [];
      for (const chevron of document.querySelectorAll(".acpmux-row .cv-rotor")) {
        if (!laidOut(chevron)) continue;
        const path = chevron.matches("svg") ? chevron.querySelector("path") : chevron.querySelector("svg path");
        if (!path) continue;
        const glyph = path.getBoundingClientRect();
        let gap: number | null = null;
        let trail = false;
        const tool = chevron.parentElement;
        const container = tool?.parentElement;
        const tools = container?.matches(".cv-tools")
          ? container
          : container?.matches(".cv-tool-with-visual")
            ? container.parentElement
            : null;
        const topLevelTool =
          chevron.matches(".cv-tool__chevron") &&
          tool?.matches(".cv-tool[data-tool-id]") === true &&
          tools?.matches(".cv-tools") === true &&
          tools.parentElement?.matches(".acpmux-row") === true;
        let row: Element = chevron;
        // The nearest box around the chevron that holds words before it on its line: its own toggle,
        // or the line a chevron-only toggle sits on.
        for (let scope = chevron.parentElement; scope; scope = scope.parentElement) {
          row = scope;
          const words = wordsEnd(scope, glyph, chevron);
          if (words !== null) {
            gap = glyph.left - words.end;
            trail = words.trail;
            break;
          }
          if (scope.classList.contains("acpmux-row")) break;
        }
        // The chip's own box, not its words: its padding is not room between it and the glyph.
        let chip: number | null = null;
        const middle = (glyph.top + glyph.bottom) / 2;
        for (const box of row.querySelectorAll(".cv-agent-tag, .cv-agentmsg__name")) {
          const rect = box.getBoundingClientRect();
          if (rect.width === 0 || rect.top > middle || rect.bottom < middle || rect.left >= glyph.left) continue;
          if (chip === null || glyph.left - rect.right < chip) chip = glyph.left - rect.right;
        }
        // A chip's box is the words' end when it is nearer than its label's text (its padding is the chip's).
        if (chip !== null && (gap === null || chip < gap)) gap = chip;
        let preview: number | null = null;
        const owner = chevron.closest(".cv-agentmsg__line");
        const shown = owner?.querySelector(".cv-agentmsg__preview");
        if (shown && shown.textContent?.trim() && laidOut(shown) && readable(shown))
          preview = shown.getBoundingClientRect().width;
        const line = chevron.closest(".acpmux-row")!.getBoundingClientRect();
        const control = chevron.getBoundingClientRect();
        out.push({
          row: `${row.className || row.tagName} | ${(row.textContent || "").replace(/\s+/g, " ").trim().slice(0, 50)}`,
          gap,
          chip,
          preview,
          trail,
          tool: topLevelTool,
          width: glyph.width,
          height: glyph.height,
          edge: line.right - control.right,
          open: chevron.classList.contains("is-open"),
        });
      }
      return out;
    }, TRAIL);

  const measured = new Map<string, Promise<Chevron[]>>();
  const of = (scene: (typeof SCENES)[number], width: number, reusablePage?: Page): Promise<Chevron[]> => {
    const key = `${scene.entry}#${scene.variant}@${width}`;
    const known = measured.get(key);
    if (known) return known;
    const pending = (async () => {
      const page =
        reusablePage ??
        (await browser.newPage({ viewport: { width: width + 40, height: 1100 }, deviceScaleFactor: 2 }));
      try {
        if (reusablePage) await page.setViewportSize({ width: width + 40, height: 1100 });
        const url = new URL(
          galleryFrame(scene.entry, { variant: scene.variant, width, reducedMotion: "true" }),
          server.origin,
        );
        url.pathname = server.framePath;
        await page.goto(url.href);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, {
          timeout: 120_000,
        });
        await page.evaluate(async () => {
          if (document.documentElement.dataset.galleryReady !== "1") throw new Error(document.body.innerText);
          await document.fonts.ready;
        });
        await page.mouse.move(0, 0);
        await page.evaluate(async () => {
          const running = document
            .getAnimations()
            .filter(
              (animation) =>
                animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
            );
          await Promise.allSettled(running.map((animation) => animation.finished));
        });
        const result = await measure(page);
        // A fast-checks run keeps a still of every scene it measured.
        const out = process.env.FAST_CHECKS_OUT;
        if (out)
          await page.screenshot({
            path: path.join(out, `chevrons-${key.replace(/[^\w.@-]+/g, "_")}.png`),
            fullPage: true,
          });
        if (LOG) console.log(`CHEVRONS ${key}\n${result.map((each) => JSON.stringify(each)).join("\n")}`);
        return result;
      } finally {
        if (!reusablePage) await page.close();
      }
    })();
    measured.set(key, pending);
    pending.catch(() => {
      if (measured.get(key) === pending) measured.delete(key);
    });
    return pending;
  };

  beforeAll(async () => {
    const queue = SCENES.flatMap((scene) => WIDTHS.map((width) => ({ scene, width })));
    const workerCount = Math.min(4, queue.length);
    await Promise.all(
      Array.from({ length: workerCount }, async () => {
        const page = await browser.newPage({
          viewport: { width: WIDTHS[0]! + 40, height: 1100 },
          deviceScaleFactor: 2,
        });
        try {
          for (;;) {
            const next = queue.pop();
            if (!next) return;
            await of(next.scene, next.width, page);
          }
        } finally {
          await page.close();
        }
      }),
    );
  });

  for (const scene of SCENES)
    for (const width of WIDTHS) {
      const name = `${scene.entry}#${scene.variant} at ${width}px`;
      test(`${name}: has disclosure chevrons to measure`, async () => {
        expect((await of(scene, width)).length).toBeGreaterThan(0);
      });
      test(`${name}: every chevron starts ${MIN_GAP}-${MAX_GAP}px after its words`, async () => {
        // After its label's words, never after a trailing status or duration at the line's end.
        // A live "Working for" line holds its clock twice (the sizer and the ticking one): its gap is
        // measured over both, so it is left to the chevron-column test.
        const far = (await of(scene, width))
          .filter(({ tool }) => !tool)
          .filter(
            ({ gap, trail, row }) =>
              !row.includes("Working for") && (trail || gap === null || gap < MIN_GAP - 0.5 || gap > MAX_GAP + 0.5),
          );
        expect(far).toEqual([]);
      });
      test(`${name}: top-level tool-call chevrons trail the row`, async () => {
        const far = (await of(scene, width)).filter(({ tool }) => tool).filter(({ edge }) => edge < -0.5 || edge > 1.5);
        expect(far).toEqual([]);
      });
      test(`${name}: a chevron after a chip starts at least ${MIN_CHIP_GAP}px from it`, async () => {
        const close = (await of(scene, width)).filter(({ chip }) => chip !== null && chip < MIN_CHIP_GAP - 0.5);
        expect(close).toEqual([]);
      });
      test(`${name}: a preview that shows keeps ${MIN_PREVIEW}px`, async () => {
        const squeezed = (await of(scene, width)).filter(({ preview }) => preview !== null && preview < MIN_PREVIEW);
        expect(squeezed.map(({ row, preview }) => `${row} (${preview}px)`)).toEqual([]);
      });
      test(`${name}: a closed chevron points right and an open one down`, async () => {
        const wrong = (await of(scene, width)).filter(({ width: wide, height, open }) =>
          open ? wide <= height : height <= wide,
        );
        expect(wrong).toEqual([]);
      });
    }
});

// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A transcript at its latest message stays at its bottom (Leo 2026-10-21: "WHY IS THIS NOT
// IMMEDIATELY PUTTING ME AT THE BOTTOM EVERY SINGLE TIME"). A long chat opens at its end with
// nothing sliding it; a reply streamed a chunk per frame, and a tool row coming in under it, move
// the view in the frame that draws them, with no glide holding the new text below the view's foot;
// a prompt sent while the reader is scrolled up lands at the bottom on the next painted frame; a
// prompt sent while the chat still pages back to the reader's saved place opens it at the bottom
// instead; and a reader who scrolled up is left where they scrolled while the reply grows. On base
// every chunk glided in (180 ms each), and a send left a scrolled-up reader where they were.
// A streamed reply is read as the frame paints it: at the frame's last resize, after the pane's own
// observer has placed the rows. Its observer used to measure the reply, then render, and that
// render committed the reply's next reveal step: the reply grew after it was measured, and the
// frame painted its newest line 13-37 px past the view's foot (#23807 review).
//
// Real Chromium and WebKit from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { SINCE_DIVIDER } from "../src/agent-session/acpmux/model";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("transcript-pinned-bottom.test.ts", async () => {
  setDefaultTimeout(120_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`transcript-pinned-bottom: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }
  if (engines.length === 0) {
    describe.skip("pinned bottom", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/transcript-follow.html");
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  type Row = { id: string; kind: string; text?: string; version: number; at: number; [key: string]: unknown };
  let at = 0;
  const row = (id: string, kind: string, text?: string, extra: Record<string, unknown> = {}): Row => ({
    id,
    kind,
    text,
    version: 1,
    at: (at += 1_000),
    ...extra,
  });
  const paragraph = (index: number) =>
    `Paragraph ${index}. The keeper climbed to the gallery and wiped the salt from the lantern glass, ` +
    "then watched the light sweep the water for a while before going back down.";
  // Rich rows whose estimates differ from what draws: a heading, a list, a table and a code block.
  const rich = (index: number) =>
    `## Step ${index}\n\n${paragraph(index)}\n\n- one\n- two\n- three\n\n| a | b |\n| - | - |\n| ${index} | x |\n\n` +
    "```ts\nconst keeper = lantern.light();\nkeeper.sweep(water);\n```";
  const history = (turns: number): Row[] =>
    Array.from({ length: turns }, (_, index) => [
      row(`t${index}-user`, "user", `Question ${index}`),
      row(`t${index}-answer`, "assistant", rich(index)),
      row(`t${index}-end`, "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
    ]).flat();
  const tool = (id: string) =>
    row(id, "activity", undefined, {
      items: [{ kind: "tool", text: "", tool: { id, title: `Read src/${id}.ts`, kind: "read", status: "completed" } }],
    });

  const show = (page: Page, rows: Row[]) =>
    page.evaluate((shown) => (window as unknown as { __showRows(rows: unknown): void }).__showRows(shown), rows);
  const painted = (page: Page, count = 1) =>
    page.evaluate(async (n) => {
      for (let left = n; left > 0; left--) await window.cmuxPaintFrame();
    }, count);

  type Frame = { fromEnd: number; glides: number };
  /// Samples every painted frame until `__stopSamples`: how far the offset is from the scroller's
  /// end, and how many animations move the thread (a glide holds the new text below the view's foot).
  const sample = (page: Page) =>
    page.evaluate(() => {
      const frames: { fromEnd: number; glides: number }[] = [];
      const own = window as unknown as { __samples: typeof frames; __stopSamples: () => void };
      own.__samples = frames;
      own.__stopSamples = window.cmuxAfterPaint(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        const thread = scroller?.querySelector<HTMLElement>(".acpmux-thread");
        if (!scroller || !thread || !scroller.querySelector(".acpmux-row")) return;
        frames.push({
          fromEnd: Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop),
          glides: thread.getAnimations().length,
        });
      });
    });
  const samples = (page: Page) =>
    page.evaluate(() => {
      const own = window as unknown as { __samples: Frame[]; __stopSamples: () => void };
      own.__stopSamples();
      return own.__samples;
    });
  /// From now until `resizes`, how far the view sits from its end as each frame that resized
  /// anything paints: read at that frame's last ResizeObserver callback, which comes after the
  /// pane's own (observers run in the order they were made) and right before the paint. A read
  /// after the paint can come after a later task has grown the reply (a render the next frame's
  /// observer places before it paints), a state no frame showed. Growth always resizes a row, so a
  /// frame that resized nothing moved nothing.
  const watchResizes = (page: Page) =>
    page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const own = window as unknown as { __resizes: Map<number, number>; __stopResizes: () => void };
      const resizes = new Map<number, number>();
      own.__resizes = resizes;
      let frame = 0;
      const observer = new ResizeObserver(() => {
        resizes.set(frame, Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop));
      });
      const observeAll = () => {
        for (const row of scroller.querySelectorAll(".acpmux-row, .acpmux-thread")) observer.observe(row);
      };
      observeAll();
      const added = new MutationObserver(observeAll);
      added.observe(scroller, { childList: true, subtree: true });
      // The frame count moves in each frame's callbacks, before its observers run.
      const stop = window.cmuxAfterPaint(
        () => {},
        () => (frame += 1),
      );
      own.__stopResizes = () => {
        stop();
        added.disconnect();
        observer.disconnect();
      };
    });
  /// From now until `rowTops`, where the row at the view's top sits in the view on every painted frame:
  /// the reader's place. Not the offset: rows above the view mounted after a jump are measured later,
  /// and the anchor moves the offset by their estimate error in the frame that draws them, the row
  /// staying where it was.
  const watchRow = (page: Page, rowSelector = TRANSCRIPT_ROW) =>
    page.evaluate((rowSelector) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const view = scroller.getBoundingClientRect();
      const id = [...scroller.querySelectorAll<HTMLElement>(rowSelector)].find(
        (row) => row.getBoundingClientRect().bottom > view.top + 1,
      )!.dataset.rowId!;
      const at = () => {
        const row = scroller.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(id)}"]`);
        return row ? row.getBoundingClientRect().top - view.top : null;
      };
      const first = at();
      const tops: (number | null)[] = first === null ? [] : [first];
      const own = window as unknown as { __rowTops: typeof tops; __stopRowTops: () => void };
      own.__rowTops = tops;
      own.__stopRowTops = window.cmuxAfterPaint(() => {
        tops.push(at());
      });
    }, rowSelector);
  const rowTops = (page: Page) =>
    page.evaluate(() => {
      const own = window as unknown as { __rowTops: (number | null)[]; __stopRowTops: () => void };
      own.__stopRowTops();
      return own.__rowTops;
    });
  const scrollTop = (page: Page) =>
    page.evaluate(() => document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop);
  const resizes = (page: Page) =>
    page.evaluate(() => {
      const own = window as unknown as { __resizes: Map<number, number>; __stopResizes: () => void };
      own.__stopResizes();
      return [...own.__resizes.values()];
    });
  /// How far the view rests from its end, once its frames have painted.
  const fromEnd = (page: Page) =>
    page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      return Math.round(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop);
    });

  for (const [name] of engines) {
    test(`${name}: a long chat opens at its bottom, a streamed reply and a tool row keep it there on every frame`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 560 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window);
      const opened = history(120);
      // From the first painted frame that has rows: the open, as drawn heights replace estimates.
      await sample(page);
      await show(page, opened);
      await painted(page, 30);
      const open = await samples(page);
      expect(open.length).toBeGreaterThan(0);
      // Drawn where it rests from its first frame: nothing slides it from estimated heights.
      expect(open.filter((frame) => frame.glides > 0)).toEqual([]);
      expect(await fromEnd(page)).toBeLessThanOrEqual(1);

      // A reply streamed a chunk per frame, with a tool row arriving under it part way.
      await sample(page);
      await watchResizes(page);
      const prompt = row("live-user", "user", "Tell me about the lighthouse.");
      let text = "";
      for (let index = 0; index < 40; index += 1) {
        text += `${index ? "\n\n" : ""}${paragraph(index)}`;
        const answer = row("live-answer", "assistant", text, { version: index + 1, streaming: true });
        await show(page, [...opened, prompt, answer, ...(index >= 20 ? [tool("live-read")] : [])]);
        await painted(page);
      }
      await painted(page, 10);
      // Each chunk moves the view in the frame that draws it: nothing glides the new text up from
      // under the view's foot, no frame paints the reply's newest line below it, and the view rests
      // at its end.
      expect((await samples(page)).filter((frame) => frame.glides > 0)).toEqual([]);
      const grown = await resizes(page);
      expect(grown.length).toBeGreaterThan(20);
      expect(grown.filter((distance) => distance > 1)).toEqual([]);
      expect(await fromEnd(page)).toBeLessThanOrEqual(1);
      await page.close();
    });

    test(`${name}: scrolled up, growth leaves the reader where they are, and a send puts them at the bottom`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 560 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window);
      const opened = history(60);
      await show(page, opened);
      await painted(page, 10);
      expect(await fromEnd(page)).toBeLessThanOrEqual(1);

      // The reader scrolls up: a wheel event, then the offset it moves (headless WebKit on Linux does
      // not scroll this page for Playwright's wheel).
      await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        scroller.dispatchEvent(new WheelEvent("wheel", { deltaY: -1_500, bubbles: true }));
        scroller.scrollTop -= 1_500;
      });
      await painted(page, 5);
      await watchRow(page);
      let text = "";
      for (let index = 0; index < 10; index += 1) {
        text += `${index ? "\n\n" : ""}${paragraph(index)}`;
        await show(page, [...opened, row("more-answer", "assistant", text, { version: index + 1, streaming: true })]);
        await painted(page);
      }
      await painted(page, 5);
      // The row the reader was reading stays where it was on every frame the reply grew under it.
      const tops = await rowTops(page);
      expect(tops.length).toBeGreaterThan(10);
      expect(tops.filter((top) => top === null || Math.abs(top - tops[0]!) > 0.5)).toEqual([]);
      // And once its rows are drawn, the offset rests.
      const settled = await scrollTop(page);
      await painted(page, 5);
      expect(await scrollTop(page)).toBeCloseTo(settled, 0);

      // A send while scrolled up cuts to the bottom at once (Leo, 2026-11-11: "that slow settle
      // animation is just so bad. Like, just do it."), and the prompt's row and its reply arrive there.
      await sample(page);
      await page.evaluate(() => (window as unknown as { __send(): void }).__send());
      await painted(page);
      const answered = [...opened, row("more-answer", "assistant", text, { version: 11 })];
      await show(page, [...answered, row("sent-user", "user", "And then?", { pending: true })]);
      await painted(page, 2);
      await show(page, [
        ...answered,
        row("sent-user", "user", "And then?"),
        row("sent-answer", "assistant", paragraph(99), { streaming: true }),
      ]);
      await painted(page, 30);
      const sent = await samples(page);
      // The first frame may still be the one before the send; from the next on the view is at the
      // end, with no frame on the way down, and it stays there.
      expect(sent.length).toBeGreaterThan(10);
      expect(sent.slice(1).filter((frame) => frame.fromEnd > 1)).toEqual([]);
      expect(sent.slice(-10).filter((frame) => frame.fromEnd > 1)).toEqual([]);
      await page.close();
    });

    test(`${name}: a saved place older than the loaded tail opens the chat at the bottom at once, and a send keeps it there`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 560 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRows" in window);
      // The saved place is a row older than the loaded tail: the chat shows what it holds, at its
      // latest message, instead of paging back for it unseen (Leo 2026-11-05: "Just load the recent
      // bits and render, like, what you already have").
      await page.evaluate(() =>
        (window as unknown as { __openAt(anchor: unknown): void }).__openAt({ rowId: "t-older-answer", offset: 0 }),
      );
      const opened = history(60);
      await show(page, opened);
      await painted(page, 10);
      const seeking = () => page.evaluate(() => document.querySelector(".acpmux-scroll")!.hasAttribute("data-seeking"));
      expect({ seeking: await seeking(), atEnd: (await fromEnd(page)) <= 1 }).toEqual({ seeking: false, atEnd: true });
      await page.evaluate(() => (window as unknown as { __send(): void }).__send());
      await painted(page, 3);
      expect({ seeking: await seeking(), atEnd: (await fromEnd(page)) <= 1 }).toEqual({ seeking: false, atEnd: true });
      // It follows from there: the prompt's row arrives at the bottom.
      await show(page, [...opened, row("sent-user", "user", "And then?")]);
      await painted(page, 5);
      expect(await fromEnd(page)).toBeLessThanOrEqual(1);
      await page.close();
    });

    test(`${name}: inserted New and date rows keep the pinned tail still when idle and streaming`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 560 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRawRows" in window);

      const tail = row("pinned-tail", "assistant", paragraph(999));
      const opened = [...history(60), tail];
      const divider = {
        id: SINCE_DIVIDER,
        kind: SINCE_DIVIDER,
        version: 1,
        at: (at += 1_000),
        since: { key: "session-1:120", seq: 120, turns: 1 },
      } satisfies Row;
      const date = row("inserted-date", "date", undefined, { at: Date.UTC(2026, 10, 20, 9, 15) });
      const inserted = [divider, date];

      const showRaw = (rows: Row[]) =>
        page.evaluate(
          (shown) => (window as unknown as { __showRawRows(rows: unknown): void }).__showRawRows(shown),
          rows,
        );
      const tailSelector = `.acpmux-row[data-row-id="${tail.id}"]`;
      const rendererSelector = (extra: Row) =>
        extra.kind === SINCE_DIVIDER ? ".cv-since" : ".cv-date-line";
      const assertRenderer = async (extra: Row) => {
        const renderer = page.locator(
          `.acpmux-row[data-row-id="${extra.id}"] ${rendererSelector(extra)}`,
        );
        expect(await renderer.count()).toBe(1);
        if (extra.kind === "date") expect((await renderer.textContent())?.trim()).not.toBe("");
      };

      await showRaw(opened);
      await painted(page, 20);
      expect(await fromEnd(page)).toBeLessThanOrEqual(1);

      for (const [index, extra] of inserted.entries()) {
        const beforeTail = opened.slice(0, -1);
        const withExtra = [...beforeTail, extra, tail];
        await sample(page);
        await watchRow(page, tailSelector);
        await watchResizes(page);
        await showRaw(withExtra);
        await painted(page, 8);
        await assertRenderer(extra);
        const frames = await samples(page);
        const tops = await rowTops(page);
        const resized = await resizes(page);
        expect(frames, `${name} idle insertion ${index} left the end`).not.toEqual([]);
        expect(frames.filter((frame) => frame.fromEnd > 1)).toEqual([]);
        expect(tops.filter((top) => top === null || Math.abs(top - tops[0]!) > 1)).toEqual([]);
        expect(resized.filter((distance) => distance > 1)).toEqual([]);
      }

      await showRaw(opened);
      await painted(page, 12);
      for (const [index, extra] of inserted.entries()) {
        const beforeTail = opened.slice(0, -1);
        await sample(page);
        await watchRow(page, tailSelector);
        await watchResizes(page);
        for (let step = 0; step < 8; step += 1) {
          const streamed = row("streaming-insert", "assistant", paragraph(step), {
            version: step + 1,
            streaming: true,
          });
          await page.evaluate(
            (shown) => (window as unknown as { __showRowsSync(rows: unknown): void }).__showRowsSync(shown),
            [...beforeTail, streamed, extra, tail],
          );
          await painted(page);
        }
        await assertRenderer(extra);
        const frames = await samples(page);
        const tops = await rowTops(page);
        const resized = await resizes(page);
        expect(frames, `${name} streaming insertion ${index} left the end`).not.toEqual([]);
        expect(frames.filter((frame) => frame.fromEnd > 1)).toEqual([]);
        expect(tops.filter((top) => top === null || Math.abs(top - tops[0]!) > 1)).toEqual([]);
        expect(resized.filter((distance) => distance > 1)).toEqual([]);
      }
      await page.close();
    });
  }
});

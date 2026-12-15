// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A relaunch draws each visible chat from its render seed (chatSnapshot/dataSeed.ts) as the real pane in its
// first frame, at the rows, heights and scroll it had at the quit, and live rows arriving then move nothing.
// Leo, 2026-12-09, on the update relaunch: "is there a way to carry that over + have it be mildly interactable
// even as stuff comes in? ... the chats unloading and reloading cause a few shifts too".
//
// Real Chromium on the pane's dev entry and a stand-in acpmux (support/papercutChat.ts):
//   1. "before quit": a page opens the chat, the reader scrolls up into it, and the page builds its seed;
//      every row's box and the scroll offset are recorded.
//   2. "after relaunch": a new page, with acpmux holding its attach, is served the seed as the host serves it
//      (`__cmuxRestoredChat`, `__cmuxRestoredSnapshot`). Its first painted frame must show the same rows at the
//      same boxes and offset, before acpmux answered anything.
//   3. acpmux answers (same rows; then, in a second arm, one row changed): no layout-shift entry, no row in view
//      moves, the scroll offset holds.
//
//   CMUX_BROWSER_TESTS=1 bun test test/chat-render-seed-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, type Browser, type Page } from "playwright";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { PAPERCUT_CHAT, papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Box = { id: string; top: number; height: number };
type Frame = { rows: Box[]; scrollTop: number };

await requireBrowserLane("chat-render-seed-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  let browser: Browser;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
  });

  /// Every mounted transcript row's box, relative to the scroller, and its offset: one read, after a paint.
  const frame = (page: Page) =>
    page.evaluate((selector) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      const base = scroller?.getBoundingClientRect().top ?? 0;
      const view = scroller?.clientHeight ?? 0;
      const rows = [...document.querySelectorAll<HTMLElement>(selector)]
        .map((node) => {
          const rect = node.getBoundingClientRect();
          return { id: node.dataset.rowId ?? "", top: Math.round(rect.top - base), height: Math.round(rect.height) };
        })
        // Rows in view only: what the reader sees.
        .filter((box) => box.top + box.height > 0 && box.top < view);
      return { rows, scrollTop: Math.round(scroller?.scrollTop ?? 0) } as Frame;
    }, TRANSCRIPT_ROW);

  /// Layout-shift entries and row moves from now until `settle` resolves, frame by frame.
  const watchShifts = (page: Page) =>
    page.evaluate((selector) => {
      const w = window as unknown as Record<string, unknown>;
      const shifts: number[] = [];
      new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) shifts.push((entry as unknown as { value: number }).value);
      }).observe({ type: "layout-shift", buffered: false });
      const moves: string[] = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      const at = () => {
        const base = scroller?.getBoundingClientRect().top ?? 0;
        const out = new Map<string, number>();
        for (const node of document.querySelectorAll<HTMLElement>(selector)) {
          const rect = node.getBoundingClientRect();
          if (rect.bottom - base > 0 && rect.top - base < (scroller?.clientHeight ?? 0))
            out.set(node.dataset.rowId ?? "", Math.round(rect.top - base));
        }
        return out;
      };
      let last = at();
      const top0 = scroller?.scrollTop ?? 0;
      let scrollMoved = 0;
      let running = true;
      const tick = () => {
        if (!running) return;
        const now = at();
        for (const [id, top] of now) {
          const was = last.get(id);
          if (was !== undefined && was !== top) moves.push(`${id}: ${was} -> ${top}`);
        }
        last = now;
        scrollMoved = Math.max(scrollMoved, Math.abs((scroller?.scrollTop ?? 0) - top0));
        requestAnimationFrame(tick);
      };
      requestAnimationFrame(tick);
      w.__seedShiftStop = () => {
        running = false;
        return { shifts, moves, scrollMoved: Math.round(scrollMoved) };
      };
    }, TRANSCRIPT_ROW);
  const stopShifts = (page: Page) =>
    page.evaluate(() =>
      (
        (window as unknown as Record<string, unknown>).__seedShiftStop as () => {
          shifts: number[];
          moves: string[];
          scrollMoved: number;
        }
      )(),
    );
  /// Two painted frames.
  const paints = (page: Page, count = 2) =>
    page.evaluate(
      (count) =>
        new Promise<void>((done) => {
          let left = count;
          const step = () => (--left <= 0 ? done() : requestAnimationFrame(step));
          requestAnimationFrame(step);
        }),
      count,
    );

  for (const arm of ["same rows", "one row changed"] as const) {
    describe(arm, () => {
      test("the relaunch's first frame is the quit's last, and live rows move nothing", async () => {
        const pane = await papercutPane(() => browser, { turns: 30, running: false, warmTimeoutMs: 200_000 });
        try {
          // 1. Before quit: scrolled up into the chat, the seed built as the page builds it at the quit.
          const before = await pane.open({ width: 900, height: 700 });
          await before.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            scroller.scrollTop = Math.max(0, scroller.scrollTop - 900);
          });
          await paints(before, 6);
          const quit = await frame(before);
          const seed = await before.evaluate(() =>
            JSON.parse(JSON.stringify(window.cmuxAcpmuxDebug?.chatSeed() ?? null)),
          );
          expect(seed).toBeTruthy();
          expect(quit.rows.length).toBeGreaterThan(3);
          expect(quit.rows.map((row) => row.id)).toContain(seed.anchor?.rowId);
          await before.close();
          const attaches = pane.methods.filter((method) => method === "_acpmux/attach").length;

          // 2. After relaunch: acpmux holds its attach; the host serves the seed before the bundle runs.
          if (arm === "one row changed") pane.recordAway(1, "turn_result", { status: "completed" });
          pane.stall(["_acpmux/attach", "_acpmux/watch"]);
          const page = await browser.newPage({ viewport: { width: 900, height: 700 } });
          await page.addInitScript(
            ({ session, seed }) => {
              const w = window as unknown as Record<string, unknown>;
              w.__cmuxRestoredChat = session;
              w.__cmuxRestoredSnapshot = seed;
            },
            { session: PAPERCUT_CHAT, seed },
          );
          await page.goto(pane.address());
          await page.locator(TRANSCRIPT_ROW).first().waitFor({ state: "attached", timeout: 60_000 });
          await paints(page, 3);
          const first = await frame(page);
          // Same rows in view, same boxes (within a px of rounding), same offset: drawn from data, no daemon.
          expect(first.rows.map((r) => r.id)).toEqual(quit.rows.map((r) => r.id));
          for (const [i, box] of first.rows.entries()) {
            expect(Math.abs(box.top - quit.rows[i]!.top)).toBeLessThanOrEqual(1);
            expect(Math.abs(box.height - quit.rows[i]!.height)).toBeLessThanOrEqual(1);
          }
          expect(Math.abs(first.scrollTop - quit.scrollTop)).toBeLessThanOrEqual(1);
          // Overscan can start on an offscreen, non-selectable footer. Select a reply the reader can see.
          const selected = await page.evaluate((selector) => {
            const view = document.querySelector(".acpmux-scroll")!.getBoundingClientRect();
            const node = [...document.querySelectorAll(selector)].find((el) => {
              const rect = el.getBoundingClientRect();
              return rect.top >= view.top && rect.bottom <= view.bottom && el.textContent?.includes("Answer ");
            });
            if (!node) return "";
            const range = document.createRange();
            range.selectNodeContents(node);
            getSelection()?.removeAllRanges();
            getSelection()?.addRange(range);
            return getSelection()?.toString() ?? "";
          }, TRANSCRIPT_ROW);
          expect(selected.length).toBeGreaterThan(0);
          expect(selected).toContain("Answer ");

          // 3. acpmux answers: nothing moves.
          await watchShifts(page);
          pane.stall([]);
          // The first page already attached. Wait for this page's request and for it to leave the seed.
          await pane.sent("_acpmux/attach", attaches);
          await page.waitForFunction((session) => {
            const state = window.cmuxAcpmuxDebug?.chatState();
            return state?.sessionId === session && state.connection !== "connecting" && !state.unavailable;
          }, PAPERCUT_CHAT);
          await paints(page, 4);
          await paints(page, 20);
          const after = await stopShifts(page);
          console.log(`chat-render-seed ${arm}: ${JSON.stringify(after)}`);
          expect(after.shifts).toEqual([]);
          expect(after.moves).toEqual([]);
          expect(after.scrollMoved).toBeLessThanOrEqual(1);
          await page.close();
        } finally {
          await pane.close();
        }
      });
    });
  }
});

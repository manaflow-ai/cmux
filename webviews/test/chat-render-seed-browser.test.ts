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
import { installPaintedFrames } from "./support/paintedFrames";
import { PAPERCUT_CHAT, papercutPane } from "./support/papercutChat";
import { installRenderedFrames } from "./support/renderedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Box = { id: string; top: number; height: number };
type Frame = { rows: Box[]; scrollTop: number };
type Probe = typeof window & {
  firstChatFrame?: Frame;
  lastChatFrame?: Frame;
  watchAttach: () => void;
  stopChatFrames: () => { shifts: number[]; moves: string[]; scrollMoved: number; frames: number };
};

await requireBrowserLane("chat-render-seed-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  let browser: Browser;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
  });

  // Install before the app starts. A locator can resolve several paints after the first visible row.
  const observeRows = async (page: Page) => {
    await installRenderedFrames(page);
    await page.addInitScript((selector) => {
      const w = window as Probe;
      const capture = (): Frame => {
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
        return { rows, scrollTop: Math.round(scroller?.scrollTop ?? 0) };
      };
      const start = () => {
        const moves: string[] = [];
        const shifts: number[] = [];
        const collect = (entries: PerformanceEntry[]) => {
          for (const entry of entries) shifts.push((entry as PerformanceEntry & { value: number }).value);
        };
        const observer = new PerformanceObserver((list) => collect(list.getEntries()));
        let scrollMoved = 0;
        let frames = 0;
        // Count layout-shift entries only during attach. Measure row positions from the first paint.
        w.watchAttach = () => {
          frames = 0;
          observer.observe({ type: "layout-shift", buffered: false });
        };
        const stop = window.cmuxFrameSnapshots(capture, (frame) => {
          if (!w.firstChatFrame && !frame.rows.length) return;
          w.firstChatFrame ??= frame;
          frames++;
          scrollMoved = Math.max(scrollMoved, Math.abs(frame.scrollTop - w.firstChatFrame.scrollTop));
          const last = w.lastChatFrame;
          if (last) {
            if (!frame.rows.length) moves.push("transcript disappeared");
            const tops = new Map(last.rows.map((row) => [row.id, row.top]));
            for (const { id, top } of frame.rows) {
              const was = tops.get(id);
              if (was !== undefined && was !== top) moves.push(`${id}: ${was} -> ${top}`);
            }
          }
          w.lastChatFrame = frame;
        });
        w.stopChatFrames = () => {
          stop();
          collect(observer.takeRecords());
          observer.disconnect();
          return { shifts, moves, scrollMoved, frames };
        };
      };
      document.addEventListener("readystatechange", start, { once: true });
    }, TRANSCRIPT_ROW);
  };

  const paints = (page: Page, count: number) =>
    page.evaluate(async (count) => {
      for (let i = 0; i < count; i++) await window.cmuxPaintFrame();
    }, count);

  for (const arm of ["same rows", "one row changed"] as const) {
    describe(arm, () => {
      test("the relaunch's first frame is the quit's last, and live rows move nothing", async () => {
        const pane = await papercutPane(() => browser, { turns: 30, running: false, warmTimeoutMs: 200_000 });
        try {
          // 1. Before quit: scrolled up into the chat, the seed built as the page builds it at the quit.
          const before = await pane.open({ width: 900, height: 700 }, observeRows);
          await before.evaluate(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            scroller.scrollTop = Math.max(0, scroller.scrollTop - 900);
          });
          await paints(before, 6);
          const quit = await before.evaluate(() => (window as Probe).lastChatFrame!);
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
          await installPaintedFrames(page);
          await observeRows(page);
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
          await page.waitForFunction(() => (window as Probe).firstChatFrame !== undefined);
          const first = await page.evaluate(() => (window as Probe).firstChatFrame!);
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
          await page.evaluate(() => (window as Probe).watchAttach());
          pane.stall([]);
          // The first page already attached. Wait for this page's request and for it to leave the seed.
          await pane.sent("_acpmux/attach", attaches);
          await page.waitForFunction((session) => {
            const state = window.cmuxAcpmuxDebug?.chatState();
            return state?.sessionId === session && state.connection !== "connecting" && !state.unavailable;
          }, PAPERCUT_CHAT);
          await paints(page, 24);
          const after = await page.evaluate(() => (window as Probe).stopChatFrames());
          console.log(`chat-render-seed ${arm}: ${JSON.stringify(after)}`);
          expect(after.frames).toBeGreaterThan(1);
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

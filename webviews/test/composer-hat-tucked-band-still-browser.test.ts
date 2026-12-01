// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// The composer hat tucked to its pill moves nothing as its variants change (Leo, 2026-11-30: "the
// composer hat is causing layout shifts when it's tucked in the small only number variation"). Tucked,
// the pill's band over the composer came with the first running line and went with the last, so the
// composer card's top and every transcript row moved by the band each time a background command started
// or ended. Now the band stays while tucked (App.tsx `hatBandKept`): hidden (nothing runs), number only
// ("^ 1", "^ 2") and back keep the composer card and the rows where they were drawn. Each change is read
// frame by frame until it settles.
//
//   CMUX_BROWSER_TESTS=1 bun test test/composer-hat-tucked-band-still-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, type Browser, type Page } from "playwright";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-hat-tucked-band-still-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  type Pane = Awaited<ReturnType<typeof papercutPane>>;
  const task = (pane: Pane, id: string, state: string) =>
    pane.record(
      "background_task_update",
      update({
        sessionUpdate: "background_task_update",
        taskId: `bg-${id}`,
        toolCallId: `call-${id}`,
        command: `bun run watch-${id}`,
        description: `Watch ${id}`,
        origin: "bash",
        state,
      }),
      "in",
    );

  /// A background shell's call (its transcript row), as the agent starts it; its task row is separate.
  const startCall = (pane: Pane, id: string) => {
    pane.record(
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: `call-${id}`,
        title: `bun run watch-${id}`,
        kind: "execute",
        status: "in_progress",
        rawInput: { command: `bun run watch-${id}`, description: `Watch ${id}`, run_in_background: true },
      }),
      "in",
    );
    pane.record(
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: `call-${id}`,
        status: "completed",
        content: [
          { type: "content", content: { type: "text", text: `Command running in background with ID: bg-${id}` } },
        ],
      }),
      "in",
    );
  };
  /// Tucks the hat as the host's display setting does (chatDisplay.ts TRAY_TUCKED_KEY).
  const tuck = (page: Page, tucked: boolean) =>
    page.evaluate(async (tucked) => {
      const source = "/chatDisplay.ts";
      const display = (await import(/* @vite-ignore */ source)) as {
        setChatDisplay(value: unknown): void;
      };
      display.setChatDisplay(tucked ? { "agentPane.display.trayTucked": true } : {});
    }, tucked);

  /// Every frame from now until stopped: the composer card's top and each row in view's top. Returns
  /// each frame whose composer or rows moved from the first frame's.
  const startFrames = (page: Page) =>
    page.evaluate((rowSelector) => {
      const w = window as unknown as { cmuxHatFrames?: { stop: () => string[] } };
      const read = () => {
        const card = document.querySelector(".acpmux-composer-box")?.getBoundingClientRect().top ?? Number.NaN;
        const view = document.querySelector(".acpmux-scroll")!.getBoundingClientRect();
        const rows = new Map<string, number>();
        for (const row of document.querySelectorAll<HTMLElement>(rowSelector)) {
          const box = row.getBoundingClientRect();
          if (box.height > 0 && box.bottom > view.top && box.top < view.bottom) rows.set(row.dataset.rowId!, box.top);
        }
        return { card, rows };
      };
      const first = read();
      const moves: string[] = [];
      let on = true;
      let frame = 0;
      void (async () => {
        while (on) {
          await window.cmuxPaintFrame();
          frame += 1;
          const now = read();
          if (Math.abs(now.card - first.card) > 0.5)
            moves.push(`frame ${frame}: composer ${Math.round((now.card - first.card) * 10) / 10}px`);
          for (const [id, top] of now.rows) {
            const was = first.rows.get(id);
            if (was !== undefined && Math.abs(top - was) > 0.5)
              moves.push(`frame ${frame}: ${id} ${Math.round((top - was) * 10) / 10}px`);
          }
        }
      })();
      w.cmuxHatFrames = {
        stop: () => {
          on = false;
          return moves;
        },
      };
    }, TRANSCRIPT_ROW);
  const stopFrames = (page: Page) =>
    page.evaluate(() => (window as unknown as { cmuxHatFrames: { stop: () => string[] } }).cmuxHatFrames.stop());
  /// Painted frames until the pill's own motion (the count slot's width) is over.
  const settle = (page: Page) =>
    page.evaluate(async () => {
      for (let frame = 0; frame < 40; frame += 1) await window.cmuxPaintFrame();
      for (let frame = 0; frame < 600; frame += 1) {
        const moving = document
          .getAnimations()
          .some(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
        if (!moving) return;
        await window.cmuxPaintFrame();
      }
    });
  const pill = (page: Page) =>
    page.evaluate(() => {
      const band = document.querySelector<HTMLElement>(".acpmux-tray-pull");
      return band
        ? `${band.dataset.empty !== undefined ? "band" : `pill ${band.dataset.mark ?? "chevron"}`} ${Math.round(band.getBoundingClientRect().height)}px`
        : "none";
    });

  let browser: Browser;
  let pane: Pane;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
    pane = await papercutPane(() => browser, { turns: 12, running: false, ready: ".acpmux-row" });
  });
  afterAll(async () => {
    await pane?.close();
    await browser?.close();
  });

  describe("tucked hat", () => {
    test("hidden, number only and back: the composer and the rows stay where drawn", async () => {
      const page = await pane.open({ width: 900, height: 760 });
      try {
        // Tucked with nothing ever run: the hidden variant, no pill.
        await tuck(page, true);
        await settle(page);
        const hidden = await pill(page);
        // The agent's turn runs: background shells start in it and the hat counts them.
        pane.record("user_message", {
          text: "Watch the dev server and the tests.",
          turnId: "t-hat",
          promptId: "p-hat",
        });
        pane.record("turn_started", {});
        await settle(page);
        // Each step from the hidden variant on is read frame by frame: the first shell's start is the
        // hidden band taking the pill.
        const steps: [string, () => void | Promise<void>][] = [
          [
            "a command runs: ^ 1",
            () => {
              startCall(pane, "a");
              startCall(pane, "b");
              startCall(pane, "c");
              task(pane, "a", "running");
            },
          ],
          ["a second runs: ^ 2", () => task(pane, "b", "running")],
          ["one ends: ^ 1", () => task(pane, "a", "completed")],
          ["the last ends: chevron only", () => task(pane, "b", "completed")],
          ["one runs again: ^ 1", () => task(pane, "c", "running")],
        ];
        const report: string[] = [];
        const moved: string[] = [];
        for (const [step, play] of steps) {
          await startFrames(page);
          await play();
          await settle(page);
          const moves = await stopFrames(page);
          report.push(`${step}: ${await pill(page)}, ${moves.length} moved frames`);
          moved.push(...moves.slice(0, 3).map((move) => `${step}: ${move}`));
        }
        console.log(`hat-tucked-band\nhidden: ${hidden}\n${report.join("\n")}`);
        expect(moved).toEqual([]);
        // The number-only variant showed: the play reached the pill.
        expect(report.some((line) => line.includes("pill 1"))).toBe(true);
        // The band is there in every variant, the same height.
        expect(hidden).not.toBe("none");
        expect(report.every((line) => !line.includes(": none"))).toBe(true);
      } finally {
        await page.close();
      }
    });
  });
});

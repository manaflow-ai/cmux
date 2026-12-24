// cmux-web-test-timeout: 300
// l10n-allow-file: fixture records and assertions on the English catalog's words, not shipped UI.
// The reader's own scroll always wins over the transcript's auto-scroll (report: "in a long Claude Code
// agent chat with subagents, scrolling up kept snapping back to the bottom (it eventually stopped). Also,
// while Claude works, messages sit at the top of the pane even though agentPane.display.sendScrollsToTop is
// false").
//
// A long chat with a turn running, through the pane's dev entry and a stand-in acpmux
// (support/papercutChat.ts), real Chromium. While the turn streams (reply text, commands and their output,
// a background subagent in the tray and a foreground one coming and going), the reader wheels up from the
// latest row in small trackpad-sized steps, then in mouse-sized ones. Every painted frame reads where a row
// that was in view when the reader started sits on screen: the reader only scrolls up, so that row only
// moves down. A frame where it moves up is the transcript taking the scroll back (a snap toward the end).
//
// Then a prompt sent from the latest row, with sendScrollsToTop off (the default): the prompt and the turn
// it starts sit at the bottom with earlier chat above them, not at the top of the pane over blank room.
//
//   CMUX_BROWSER_TESTS=1 bun test test/agent-pane-scroll-up-never-snaps-browser.test.ts
// SCROLL_SNAP_TRACE=1 prints each frame; SCROLL_SNAP_SHOTS=DIR saves the before/after stills.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { COMPOSER_EDITOR, MAIN_DOCK } from "../src/agent-session/acpmux/composerSelectors";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";

type Frame = { t: number; y: number | null; top: number; fromEnd: number };

await requireBrowserLane("agent-pane-scroll-up-never-snaps-browser.test.ts", async () => {
  setDefaultTimeout(290_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("scroll up never snaps", () => test("chromium", () => {}));
    return;
  }
  const TRACE = process.env.SCROLL_SNAP_TRACE === "1";
  const SHOTS = process.env.SCROLL_SNAP_SHOTS;
  let browser: Browser | undefined;
  let pane: Awaited<ReturnType<typeof papercutPane>> | undefined;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
    pane = await papercutPane(() => browser!, { turns: 50, running: true, ready: "[data-row-id]", readyNewest: true });
  });
  afterAll(async () => {
    await pane?.close();
    await browser?.close();
  });

  const update = (data: Record<string, unknown>, acpmux?: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: data, ...(acpmux ? { _meta: { acpmux } } : {}) },
  });
  const agent = (id: string, call: string, background: boolean, state = "running") => ({
    id,
    parent: null,
    name: background ? "Auditor" : "Reviewer",
    kind: "general-purpose",
    task: background ? "Audit the bottom stack" : "Review the diff",
    state,
    toolCallId: call,
    background,
  });
  const spawn = (id: string, call: string, background: boolean) => {
    pane!.record(
      "subagent_spawned",
      update(
        { sessionUpdate: "subagent_spawned", subagentSessionId: id, background },
        { subagents: [agent(id, call, background)] },
      ),
      "in",
    );
    pane!.record(
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: call,
        title: `Agent: ${background ? "Audit the bottom stack" : "Review the diff"}`,
        kind: "think",
        status: "in_progress",
        rawInput: {
          description: background ? "Audit the bottom stack" : "Review the diff",
          prompt: "Look.",
          subagent_type: "general-purpose",
          ...(background ? { run_in_background: true } : {}),
        },
      }),
      "in",
    );
  };
  const finish = (id: string, call: string, background: boolean) => {
    pane!.record(
      "subagent_state_update",
      update({ sessionUpdate: "subagent_state_update" }, { subagents: [agent(id, call, background, "completed")] }),
      "in",
    );
    pane!.record(
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: call,
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: `Done.\nagentId: ${id}` } }],
      }),
      "in",
    );
  };
  /// One beat of a working turn: a command that starts, prints and ends, reply text, and every few
  /// beats a foreground subagent that starts or finishes.
  let beat = 0;
  const work = () => {
    const n = beat++;
    const id = `snap-step-${n}`;
    pane!.record(
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: `bun test step ${n}`,
        kind: "execute",
        status: "in_progress",
        rawInput: { command: `bun test step ${n}` },
      }),
      "in",
    );
    pane!.record(
      "tool_call_update",
      update({ sessionUpdate: "tool_call_update", toolCallId: id, _meta: { terminal_output: { data: `ok ${n}\n` } } }),
      "in",
    );
    if (n % 2 === 1)
      pane!.record(
        "tool_call_update",
        update({
          sessionUpdate: "tool_call_update",
          toolCallId: `snap-step-${n - 1}`,
          status: "completed",
          content: [{ type: "content", content: { type: "text", text: `ok ${n - 1}` } }],
        }),
        "in",
      );
    pane!.record(
      "agent_message_chunk",
      update({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: `Checked step ${n}; the next one runs the suite again.\n\n` },
      }),
      "in",
    );
    if (n % 6 === 2) spawn(`snap-fg-${n}`, `snap-agent-${n}`, false);
    if (n % 6 === 5) finish(`snap-fg-${n - 3}`, `snap-agent-${n - 3}`, false);
  };

  const frames = (page: Page) =>
    page.evaluate(() => {
      const w = window as any;
      const el = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const view = el.getBoundingClientRect();
      // A row in the upper half of the view when the reader starts: older chat, not the running turn.
      const rows = [...el.querySelectorAll<HTMLElement>("[data-row-id]")].filter((row) => {
        const r = row.getBoundingClientRect();
        return r.height > 8 && r.top > view.top + 40 && r.top < view.top + view.height / 2;
      });
      const ref = rows[0]?.dataset.rowId;
      if (!ref) throw new Error("no row in view to watch");
      const log: Frame[] = [];
      const t0 = performance.now();
      const read = () => {
        const node = el.querySelector<HTMLElement>(`[data-row-id="${CSS.escape(ref)}"]`);
        log.push({
          t: Math.round(performance.now() - t0),
          y: node ? Math.round(node.getBoundingClientRect().top * 10) / 10 : null,
          top: Math.round(el.scrollTop),
          fromEnd: Math.round(el.scrollHeight - el.clientHeight - el.scrollTop),
        });
        return true;
      };
      read();
      const stop = w.cmuxAfterPaint(read);
      w.__snapWatch = () => {
        stop();
        return { ref, log };
      };
    });
  const watched = (page: Page) =>
    page.evaluate(() => (window as any).__snapWatch()) as Promise<{ ref: string; log: Frame[] }>;
  const paints = (page: Page, count: number) =>
    page.evaluate(
      (count) =>
        new Promise<void>((resolve) => {
          let n = 0;
          window.cmuxAfterPaint(() => {
            n += 1;
            if (n < count) return true;
            resolve();
            return false;
          });
        }),
      count,
    );

  /// Past this many px from the end the reader has left following (TanStackTranscript WHEEL_BREAK_PX): a
  /// first trackpad step of 3 px still follows, by design, so the turn's growth moves the rows with it then.
  const LEFT_END_PX = 4;
  /// Frames where the watched row moved up on screen after the reader left the end (the transcript took the
  /// reader's scroll back).
  const snapsIn = (log: Frame[]) => {
    const snaps: { at: number; by: number; fromEnd: number }[] = [];
    for (let i = 1; i < log.length; i++) {
      const a = log[i - 1]!;
      const b = log[i]!;
      if (a.y === null || b.y === null || a.fromEnd <= LEFT_END_PX) continue;
      if (b.y < a.y - 2) snaps.push({ at: b.t, by: Math.round(a.y - b.y), fromEnd: b.fromEnd });
    }
    return snaps;
  };

  test("wheeling up through a working turn with subagents never snaps back toward the end", async () => {
    const page = await pane!.open({ width: 1100, height: 760 });
    try {
      spawn("snap-bg", "snap-agent-bg", true);
      await page.getByText("Audit the bottom stack").first().waitFor({ timeout: 20_000 });
      for (let n = 0; n < 6; n++) work();
      await paints(page, 6);
      if (SHOTS) await page.screenshot({ path: `${SHOTS}/scroll-up-start.png` });
      const box = (await page.locator(".acpmux-scroll").boundingBox())!;
      await page.mouse.move(box.x + box.width / 2, box.y + box.height / 3);

      const results: Record<string, { snaps: ReturnType<typeof snapsIn>; travelled: number }> = {};
      for (const [label, step, steps] of [
        ["trackpad", -3, 50],
        ["mouse", -24, 16],
      ] as const) {
        // Back at the latest row (End), so each pass starts following the working turn.
        await page.keyboard.press("End");
        await paints(page, 30);
        await frames(page);
        for (let n = 0; n < steps; n++) {
          await page.mouse.wheel(0, step);
          // The turn keeps working under the reader's scroll.
          if (n % 2 === 0) work();
          await paints(page, 1);
        }
        await paints(page, 8);
        const { log } = await watched(page);
        const ys = log.map((frame) => frame.y).filter((y): y is number => y !== null);
        results[label] = { snaps: snapsIn(log), travelled: Math.round((ys.at(-1) ?? 0) - (ys[0] ?? 0)) };
        if (TRACE) console.log(label, JSON.stringify(log));
      }
      if (SHOTS) await page.screenshot({ path: `${SHOTS}/scroll-up-end.png` });
      console.log("scroll-up snaps", JSON.stringify(results));
      for (const label of Object.keys(results)) {
        expect({ label, snaps: results[label]!.snaps }).toEqual({ label, snaps: [] });
        // The reader got where they scrolled: the watched row went down the screen by their wheel.
        expect(results[label]!.travelled).toBeGreaterThan(100);
      }
    } finally {
      await page.close();
    }
  });

  test.each(["chromium", "webkit"] as const)(
    "%s: wheel across the start of a multi-viewport reply while older history and streaming are active",
    async (engine) => {
      // A separate fixture keeps the original subagent and send tests unchanged. The most recent
      // completed reply has one assistant row several viewports tall, with a running turn below it.
      const engineBrowser = engine === "chromium" ? browser! : await webkit.launch({ headless: true });
      let longPane: Awaited<ReturnType<typeof papercutPane>> | undefined;
      try {
        longPane = await papercutPane(() => engineBrowser, {
          turns: 40,
          running: true,
          answer: (n) =>
            n === 40
              ? "Answer 40: oversized reply starts here.\n\n" +
                Array.from({ length: 80 }, (_, i) => `Paragraph ${i + 1}: the completed checks are green.`).join("\n\n")
              : `Answer ${n}: the checks on the merged head are green.`,
          attachPage: 24,
          historyDelayMs: 40,
          ready: "[data-row-id]",
          readyNewest: true,
        });
        const page = await longPane.open({ width: 900, height: 600 });
        try {
          const box = (await page.locator(".acpmux-scroll").boundingBox())!;
          await page.mouse.move(box.x + box.width / 2, box.y + box.height / 3);
          await page.evaluate((rowSelector) => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const read = () => {
              const view = scroller.getBoundingClientRect();
              const rows = [...scroller.querySelectorAll<HTMLElement>(rowSelector)];
              const reply = rows.find((row) => row.textContent?.includes("Answer 40: oversized reply starts here."));
              const rect = reply?.getBoundingClientRect();
              const promptVisible = (text: string) => {
                const prompt = [...scroller.querySelectorAll<HTMLElement>(".cv-user__bubble")].find(
                  (bubble) => bubble.textContent?.trim() === text,
                );
                const box = prompt?.getBoundingClientRect();
                return Boolean(box && box.bottom > view.top && box.top < view.bottom);
              };
              return {
                y: rect ? rect.top - view.top : null,
                height: rect?.height ?? 0,
                viewport: view.height,
                promptVisible: promptVisible("Question 40"),
                olderVisible: promptVisible("Question 35"),
                ids: rows.map((row) => row.dataset.rowId),
              };
            };
            const log = [read()];
            const stop = window.cmuxAfterPaint(() => {
              log.push(read());
              return true;
            });
            const w = window as any;
            w.__oversizedRead = () => log.at(-1)!;
            w.__oversizedStop = () => {
              stop();
              return log;
            };
          }, TRANSCRIPT_ROW);
          type Sample = {
            y: number | null;
            height: number;
            viewport: number;
            promptVisible: boolean;
            olderVisible: boolean;
            ids: (string | undefined)[];
          };
          let crossed = false;
          let reachedOlder = false;
          for (let step = 0; step < 220 && !reachedOlder; step++) {
            await page.mouse.wheel(0, step % 2 === 0 ? -32 : -120);
            if (step % 3 === 0) {
              longPane.record(
                "agent_message_chunk",
                update({
                  sessionUpdate: "agent_message_chunk",
                  content: { type: "text", text: `Streaming below the reader: chunk ${step}.\n\n` },
                }),
                "in",
              );
            }
            if (step % 10 === 0) {
              // Model a reader wheel step arriving while the main thread is busy processing output.
              await page.evaluate(() => {
                const until = performance.now() + 40;
                while (performance.now() < until) {
                  // Intentional main-thread work; the stall is the simulated load.
                }
              });
            }
            await paints(page, 2);
            const after: Sample = await page.evaluate(() => (window as any).__oversizedRead());
            crossed ||= after.y !== null && after.y >= 0 && after.promptVisible;
            reachedOlder = crossed && after.olderVisible;
          }
          const log: Sample[] = await page.evaluate(() => (window as any).__oversizedStop());
          let oversized = false;
          let seenInside = false;
          let travel = 0;
          const snaps: number[] = [];
          for (let i = 1; i < log.length; i++) {
            const before = log[i - 1]!;
            const after = log[i]!;
            expect(new Set(after.ids).size).toBe(after.ids.length);
            if (after.height > 2 * after.viewport) oversized = true;
            if (after.y !== null && after.y < -after.viewport && after.y + after.height > after.viewport)
              seenInside = true;
            // Compare adjacent painted frames in visual coordinates: a page above the view may
            // change the absolute scrollTop while keeping its rows fixed on screen.
            if (
              before.y !== null &&
              after.y !== null &&
              before.y < before.viewport &&
              before.y + before.height > 0 &&
              after.y < after.viewport &&
              after.y + after.height > 0 &&
              seenInside
            ) {
              const moved = after.y - before.y;
              if (moved < -2) snaps.push(moved);
              if (moved > 0) travel += moved;
            }
          }
          expect(oversized).toBe(true);
          expect(seenInside).toBe(true);
          expect(crossed).toBe(true);
          expect(reachedOlder).toBe(true);
          expect(longPane.history.requests.some((before) => typeof before === "number")).toBe(true);
          expect(snaps).toEqual([]);
          expect(travel).toBeGreaterThan(log[0]!.viewport);
        } finally {
          await page.close();
        }
      } finally {
        await longPane?.close();
        if (engine === "webkit") await engineBrowser.close();
      }
    },
  );

  test("with sendScrollsToTop off, a prompt sent from the latest row and its turn sit at the bottom, not the top", async () => {
    const page = await pane!.open({ width: 1100, height: 760 });
    try {
      pane!.record("turn_result", { status: "completed" });
      await paints(page, 12);
      const editor = page.locator(`${MAIN_DOCK} ${COMPOSER_EDITOR}`);
      await editor.click();
      await page.keyboard.type("One more check on the bottom stack");
      await page.keyboard.press("Enter");
      const sent = page.locator('[data-row-id]:has-text("One more check on the bottom stack")').last();
      await sent.waitFor({ timeout: 20_000 });
      await paints(page, 12);
      if (SHOTS) await page.screenshot({ path: `${SHOTS}/send-while-working.png` });
      const at = await page.evaluate(() => {
        const el = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        const view = el.getBoundingClientRect();
        const rows = [...el.querySelectorAll<HTMLElement>("[data-row-id]")].filter((row) =>
          row.textContent?.includes("One more check on the bottom stack"),
        );
        const prompt = rows.at(-1)!.getBoundingClientRect();
        return {
          promptFromTop: Math.round(prompt.top - view.top),
          viewHeight: Math.round(view.height),
          fromEnd: Math.round(el.scrollHeight - el.clientHeight - el.scrollTop),
        };
      });
      console.log("send from latest", JSON.stringify(at));
      // At the latest row, with earlier chat above the prompt: it sits in the lower half of the view.
      expect(at.fromEnd).toBeLessThanOrEqual(2);
      expect(at.promptFromTop).toBeGreaterThan(at.viewHeight / 2);
    } finally {
      await page.close();
    }
  });
});

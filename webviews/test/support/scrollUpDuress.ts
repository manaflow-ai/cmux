// The scroll-up duress run, shared by its CI gate (test/transcript-scroll-up-duress.test.ts) and its perf-trend bench
// (bench/transcript-scroll-up-duress.bench.ts, in bench/web-ui-suite.ts). Leo, 2026-12-15, scrolling up a long
// coordinator chat on his trackpad: "as i scroll up there's this hitch some kind of pagination doesn't feel smooth it
// snaps back a tiny bit as i scroll... we need to be able to test these under duress to find ways to have things
// smoothly going up even at super long things and loading things and lots of stuff in the background".
//
// The real pane (test/support/papercutChat.ts) over a generated long chat (bench/godFixture.ts: tool runs, edits,
// shell output, screenshots, code, subagent chains) that pages older history in as the reader goes up. A reply streams
// into the chat's last turn the whole time, and the main thread carries other panes' work (a few ms of every frame and
// a long task now and then). The input is a trackpad's (support/trackpadGestures.ts): swipes with decaying momentum and
// the quiet frames between them, seeded, so every run gives the same steps.
//
// The invariant, read on every painted frame, quiet frames too: the row under the view's top moves on screen by
// exactly what the wheel moved the offset. A frame where it moved more than 1 px otherwise is a jump; against the
// wheel's direction (or at all, in a quiet frame) it is the snap Leo saw. The gate allows none.
//
// Frame times and long tasks are printed (PERF_ROW lines, as bench/perfRow.ts) for perf-trend, not gated here: a shared
// runner's frame clock says little about a person's display.
import type { Browser, BrowserType, Page } from "playwright";
import { godLog } from "../../bench/godFixture";
import { papercutPane, type PapercutStep } from "./papercutChat";
import { trackpadSwipes } from "./trackpadGestures";
import { traceUpwardAnchors } from "./upwardAnchorTrace";

/** Turns in the generated chat. Its older history is paged in as the reader goes up, so most of it starts unloaded. */
export const TURNS = Number(process.env.DURESS_TURNS ?? 1200);
/** Swipes a round, and rounds a run: each round is one `traceUpwardAnchors` pass, its quiet frames sampled. */
export const SWIPES = Number(process.env.DURESS_SWIPES ?? 10);
export const ROUNDS = Number(process.env.DURESS_ROUNDS ?? 8);
const SEED = Number(process.env.DURESS_SEED ?? 0x5c0011);

const log = godLog("small", { turns: TURNS, imageEvery: 25, chainEvery: 150, shape: "gemini" });
const lead: PapercutStep[] = log.events.map((event) => [
  event.dir,
  event.kind,
  event.msg as Record<string, unknown>,
  event.at,
]);
const prompts = log.events.filter((event) => event.kind === "user_message").length + 1;

export type DuressFrame = {
  drift: number | null;
  wheel: number;
  readAt: number;
  why?: string;
  room?: number;
  top?: number;
  anchor?: string | null;
};

/** A frame's unexplained move, by kind: `reversal` against the wheel, `jump` with it or in a quiet frame. */
export function judgeFrames(frames: DuressFrame[], limit = 1) {
  const jumps: { frame: number; drift: number; wheel: number; kind: "reversal" | "jump" }[] = [];
  frames.forEach((frame, index) => {
    if (frame.drift === null || Math.abs(frame.drift) <= limit) return;
    // `drift` is the row's move on screen plus the wheel's offset move: positive when the row ended lower than the
    // wheel took it. Going up (wheel < 0), a row that ends higher (drift < 0) moved back against the wheel; in a quiet
    // frame any move is against the reader, who asked for none.
    const reversal = frame.wheel === 0 || (frame.wheel < 0 ? frame.drift < 0 : frame.drift > 0);
    jumps.push({ frame: index, drift: frame.drift, wheel: frame.wheel, kind: reversal ? "reversal" : "jump" });
  });
  return jumps;
}

const percentile = (values: number[], p: number) => {
  if (!values.length) return 0;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]!;
};

const update = (update: Record<string, unknown>) => ({
  method: "session/update",
  params: { sessionId: "agent-1", update },
});
const REPLY = [
  "Checking the merge queue again. ",
  "The three PRs that were waiting on the Swift compile are green now:\n\n",
  "- #83894 merged at 08:51Z\n- #83928 is rebasing\n- #79420 waits on both\n\n",
  "```ts\nconst landed = await land(pr, { sha });\nif (!landed.ok) throw new Error(landed.reason);\n```\n\n",
  "Nothing for you yet. ",
];

/** A reply streaming into a new turn at the chat's end until `stop()`, which returns the chunks sent. */
function streamReply(pane: { record(kind: string, msg: Record<string, unknown>, dir?: string): void }) {
  pane.record("user_message", { text: "Keep landing the queue", promptId: "p-duress", turnId: "turn-duress" });
  pane.record("turn_started", {});
  let chunks = 0;
  const timer = setInterval(() => {
    chunks += 1;
    if (chunks % 40 === 0) {
      const toolCallId = `duress-tool-${chunks}`;
      pane.record(
        "tool_call",
        update({
          sessionUpdate: "tool_call",
          toolCallId,
          title: "gh pr checks",
          kind: "execute",
          status: "in_progress",
          rawInput: { command: "gh pr checks" },
        }),
        "in",
      );
      pane.record(
        "tool_call_update",
        update({ sessionUpdate: "tool_call_update", toolCallId, status: "completed" }),
        "in",
      );
      return;
    }
    const text = REPLY[chunks % REPLY.length]!;
    pane.record(
      "agent_message_chunk",
      update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } }),
      "in",
    );
  }, 30);
  return {
    stop() {
      clearInterval(timer);
      return chunks;
    },
  };
}

/** Other panes' work on this main thread: 3 ms of every frame, and a 40 ms task every half second. */
async function loadBackground(page: Page) {
  await page.evaluate(() => {
    const spin = (ms: number) => {
      const until = performance.now() + ms;
      while (performance.now() < until);
    };
    const holder = window as unknown as { __duressStop?: () => void };
    let running = true;
    const frame = () => {
      if (!running) return;
      spin(3);
      requestAnimationFrame(frame);
    };
    requestAnimationFrame(frame);
    const long = setInterval(() => spin(40), 500);
    holder.__duressStop = () => {
      running = false;
      clearInterval(long);
    };
  });
}

export async function runDuress(engine: BrowserType, name: string) {
  let browser: Browser | undefined;
  browser = await engine.launch({ headless: true });
  const pane = await papercutPane(() => browser!, {
    turns: 1,
    running: false,
    lead,
    attachPage: 160,
    session: { turnCount: prompts },
    daemonIndexes: true,
    askedPageSize: true,
    production: {},
  });
  let stopStream: (() => number) | undefined;
  try {
    const page = await pane.open({ width: 900, height: 800 }, async (page) => {
      // DURESS_RULE=virtual-core: an A/B of useChatVirtualizer's resize rule (`resizeMovesScroll`), through its probe.
      if (process.env.DURESS_RULE)
        await page.addInitScript((rule: string) => {
          (globalThis as Record<string, unknown>).__cmuxResizeTrace = [];
          (globalThis as Record<string, unknown>).__cmuxResizeRule = rule;
        }, process.env.DURESS_RULE);
      await page.addInitScript(() => {
        // Each offset write (scrollController `__cmuxScrollTrace`, which changes nothing it traces), on the page's
        // clock: a jump names what moved the view in its frame. Not useChatVirtualizer's `__cmuxResizeTrace`: it
        // installs its own resize rule, and the gate measures the app's.
        (globalThis as Record<string, unknown>).__cmuxScrollTrace = [];
      });
      // DURESS_STACKS=1: the call stack of each offset write to the chat scroller, to tell its writers apart.
      if (process.env.DURESS_STACKS)
        await page.addInitScript(() => {
          const stacks: { at: number; stack: string }[] = [];
          (globalThis as Record<string, unknown>).__duressStacks = stacks;
          const own = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop")!;
          Object.defineProperty(Element.prototype, "scrollTop", {
            configurable: true,
            get(this: Element) {
              return own.get!.call(this);
            },
            set(this: Element, value: number) {
              if (this.classList.contains("acpmux-scroll") && stacks.length < 20_000)
                stacks.push({
                  at: performance.now(),
                  stack: (new Error().stack ?? "").split("\n").slice(2, 9).join(" <- "),
                });
              own.set!.call(this, value);
            },
          });
        });
    });
    await page.emulateMedia({ reducedMotion: "no-preference" });
    const view = (await page.locator(".acpmux-scroll").boundingBox())!;
    await page.mouse.move(view.x + view.width / 2, view.y + view.height / 2);
    // Long tasks (Chromium; WebKit has no longtask entries).
    await page.evaluate(() => {
      const holder = window as unknown as { __duressLong: number[] };
      holder.__duressLong = [];
      try {
        new PerformanceObserver((list) => {
          for (const entry of list.getEntries()) holder.__duressLong.push(entry.duration);
        }).observe({ type: "longtask", buffered: false });
      } catch {}
    });
    // A reply streams into a new turn at the chat's end for the whole run, through the stand-in daemon as acpmux
    // sends it (a text chunk every 30 ms, code and lists among it, a tool call every 40 chunks), while the reader
    // swipes up through the older turns above it.
    const stream = streamReply(pane);
    stopStream = stream.stop;
    await loadBackground(page);

    const frames: DuressFrame[] = [];
    /// The first mounted row's place in the whole chat: it falls as older pages come in.
    let topPosInSet = 0;
    let wheelPixels = 0;
    for (let round = 0; round < ROUNDS; round++) {
      const trace = await page.evaluate(traceUpwardAnchors, {
        steps: trackpadSwipes(SWIPES, SEED + round),
        restFrames: 0,
      });
      if (trace.cancelledWheels) throw new Error(`${trace.cancelledWheels} wheel events cancelled`);
      wheelPixels += trace.wheelPixels;
      const causes = (await page.evaluate(() => {
        const holder = globalThis as unknown as {
          __cmuxScrollTrace: { writer: string; from: number; to: number; at: number }[];
        };
        const stacks = (globalThis as unknown as { __duressStacks?: { at: number; stack: string }[] }).__duressStacks;
        const resizes = (
          globalThis as unknown as {
            __cmuxResizeTrace?: {
              at: number;
              index: number;
              key: string;
              live?: number;
              hold?: number;
              start: number;
              size: number;
              delta: number;
              offset: number;
              adjusted: boolean;
            }[];
          }
        ).__cmuxResizeTrace;
        return {
          writes: holder.__cmuxScrollTrace.splice(0),
          stacks: stacks ? stacks.splice(0) : [],
          resizes: resizes ? resizes.splice(0) : [],
        };
      })) as {
        writes: { writer: string; from: number; to: number; at: number }[];
        stacks: { at: number; stack: string }[];
        resizes: {
          at: number;
          index: number;
          key: string;
          live?: number;
          hold?: number;
          start: number;
          size: number;
          delta: number;
          offset: number;
          adjusted: boolean;
        }[];
      };
      let since = -Infinity;
      for (const sample of trace.samples) {
        const inFrame = <T extends { at: number }>(list: T[]) =>
          list.filter((each) => each.at > since && each.at <= sample.readAt);
        const why = inFrame(causes.writes).map((each) => `write ${each.writer} ${(each.to - each.from).toFixed(2)}`);
        why.push(...inFrame(causes.stacks).map((each) => `at ${each.stack.replace(/\s+/g, " ")}`));
        // DURESS_RULE=anchor (the list's own rule, so nothing changes) also records each size change in the frame.
        why.push(
          ...inFrame(causes.resizes).map(
            (each) =>
              `resize #${each.index} ${String(each.key).split(":").at(-1)} ${each.delta.toFixed(2)} at ${(each.start - each.offset).toFixed(0)}..${(each.start + each.size - each.offset).toFixed(0)}${each.adjusted ? " moved" : ""} off ${each.offset.toFixed(0)} live ${each.live?.toFixed(0)} hold ${each.hold?.toFixed(0)}`,
          ),
        );
        since = sample.readAt;
        frames.push({
          drift: sample.drift,
          wheel: sample.wheelPixels,
          readAt: sample.readAt,
          why: why.slice(0, 16).join("; "),
          room: sample.room,
          anchor: sample.anchorId,
          top: sample.scrollTop,
        });
      }
      topPosInSet = await page.evaluate(() =>
        Number(document.querySelector(".acpmux-row")?.getAttribute("aria-posinset") ?? 0),
      );
    }
    const streamed = stream.stop();
    const streaming = streamed > SWIPES * ROUNDS;
    const long = (await page.evaluate(
      () => (window as unknown as { __duressLong: number[] }).__duressLong,
    )) as number[];
    await page.evaluate(() => (window as unknown as { __duressStop?: () => void }).__duressStop?.());
    const intervals = frames.slice(1).map((frame, index) => frame.readAt - frames[index]!.readAt);
    const jumps = judgeFrames(frames);
    const reversals = jumps.filter((jump) => jump.kind === "reversal");
    const compared = frames.filter((frame) => frame.drift !== null);
    const summary = {
      engine: name,
      turns: TURNS,
      streaming,
      streamedChunks: streamed,
      frames: frames.length,
      compared: compared.length,
      wheelPixels: Math.round(wheelPixels),
      topPosInSet,
      reversals: reversals.length,
      jumps: jumps.length,
      maxDriftPx: Math.round(Math.max(0, ...compared.map((frame) => Math.abs(frame.drift!))) * 100) / 100,
      frameP50: Math.round(percentile(intervals, 50) * 100) / 100,
      frameP95: Math.round(percentile(intervals, 95) * 100) / 100,
      over8ms: intervals.filter((ms) => ms > 1000 / 120).length,
      longTasks: long.length,
    };
    console.log(`transcript-scroll-up-duress ${JSON.stringify(summary)}`);
    for (const jump of jumps.slice(0, 20))
      console.log(
        `transcript-scroll-up-duress ${name} ${jump.kind} frame ${jump.frame} drift ${jump.drift.toFixed(2)} wheel ${jump.wheel.toFixed(2)} (${frames[jump.frame]?.why || "no offset write in frame"}) anchor ${frames[jump.frame]?.anchor} room ${frames[jump.frame - 1]?.room}>${frames[jump.frame]?.room} top ${Math.round(frames[jump.frame - 1]?.top ?? 0)}>${Math.round(frames[jump.frame]?.top ?? 0)}`,
      );
    // The position-error trace, one value a frame (null: the anchor left the view), for the before/after plot.
    if (process.env.DURESS_TRACE)
      await Bun.write(
        `${process.env.DURESS_TRACE}.${name}.json`,
        JSON.stringify(frames.map((frame) => [frame.wheel, frame.drift])),
      );
    for (const row of [
      {
        name: `transcript_scroll_up_duress.${name}.reversal_count`,
        p50: reversals.length,
        p95: reversals.length,
        unit: "count",
        target: 0,
      },
      {
        name: `transcript_scroll_up_duress.${name}.max_drift_px`,
        p50: summary.maxDriftPx,
        p95: summary.maxDriftPx,
        unit: "px",
        target: 1,
      },
      {
        name: `transcript_scroll_up_duress.${name}.frame_interval`,
        p50: summary.frameP50,
        p95: summary.frameP95,
        unit: "ms",
      },
    ])
      console.log(`PERF_ROW ${JSON.stringify(row)}`);
    return { summary, jumps, reversals, compared: compared.length, streaming };
  } finally {
    stopStream?.();
    await pane.close();
    await browser.close();
  }
}

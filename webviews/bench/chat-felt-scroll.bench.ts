// l10n-allow-file: benchmark output, not shipped UI.
// What a person feels scrolling a chat that grew long: frame time while they scroll, and how long Jump to latest takes
// to paint the newest row, in a grown chat of ROWS rows beside a small one, idle and while the chat streams.
// Leo, 2026-11-29: "honestly how about we either go further on the goal or find more goals and better goals? without
// trying to reward hack, of course"; and on the bound: "ya ok i'd like us to aim for smooth 120hz tbh".
// (cmuxterm-hq goals/chats-flat-at-any-length.md, part A1: absolute bounds beside the ratios, at 100k and 1M rows.)
//
// Per size (a launch of its own: the production pane on grownChat.ts's stand-in acpmux, a one-turn chat that then
// grows by size/2 finished turns live while open), in two states, idle and streaming (a turn taking TPS reply chunks a
// second the whole time, the reader scrolled away from it):
//   scroll   real wheel input (Input.dispatchMouseEvent through Playwright) over the transcript, WHEEL_PX a notch every
//            16 ms, up for SCROLL_S/2 seconds and down for the rest, ROUNDS times. Every frame of it is read after
//            it painted (test/support/paintedFrames.ts: the read is a task posted from the frame's callback, so it
//            runs once the frame's style, layout, paint and commit are done):
//              frame_work   the frame's main-thread time, from its begin (the rAF timestamp) to that read: p50, p99;
//              over_budget  frames whose work passed 8.33 ms, the 120 Hz budget (bound 0);
//              gap          the interval between painted frames (p99; headless Chromium runs 60 Hz, so 16.7 is a met
//                           vsync), and late frames, gaps over 1.5 vsyncs of 60 Hz (a frame the main thread missed);
//              long_frames  long-animation-frame entries (PerformanceObserver, 50 ms and over) and the longest.
//   jump     JUMPS times: the reader wheels far up (unmeasured), then alternately clicks Jump to latest with the
//            real mouse and presses End with the page focused (VirtualTranscript `endKey`); from the input event's
//            timeStamp to the first painted frame whose transcript viewport shows the newest row's end (the last grown
//            answer idle, the streaming reply while it streams): p50, p95, max, and jumps that never showed it in
//            JUMP_TIMEOUT_MS.
// Rows (PERF_ROW chat_felt.scroll.{rows}.{state}_{metric}): frame_work_p99 (p50 field: the p50, p95 field: the p99;
// target 8.33), over_budget_frames (target 0), gap_p99, late_frames, long_frames, jump_bottom (target 100), and, for
// each size beside the first (the base, default 200 rows: the smallest chat that scrolls; an empty chat has nothing to
// scroll or jump to), the ratios frame_work_p99_ratio and jump_bottom_ratio over the base.
// Headless Chromium cannot show 120 Hz: frame_work and over_budget are the pre-check; the NIGHTLY probe on a ProMotion
// Mac is the proof.
//   bun bench/chat-felt-scroll.bench.ts [--sizes 200,100000,1000000] [--states idle,stream] [--scroll-s 6]
//     [--rounds 2] [--jumps 6] [--wheel 200] [--tps 30]
// GROW_WAIT_S (default 3600): how long a size waits for the page to show its last grown turn before it is reported
// as not loaded (with how far it got), and the next size runs.
/// <reference types="bun" />
import type { CDPSession, Page } from "playwright";
import { installPaintedFrames } from "../test/support/paintedFrames";
import { chromium } from "./browsers";
import { grownChatDaemon, servePane } from "./grownChat";
import { perfRow, TARGET_MS } from "./perfRow";

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const SIZES = (flag("--sizes") ?? "200,100000,1000000").split(",").map(Number);
const STATES = (flag("--states") ?? "idle,stream").split(",") as ("idle" | "stream")[];
const SCROLL_S = Number(flag("--scroll-s") ?? 6);
const ROUNDS = Number(flag("--rounds") ?? 2);
const JUMPS = Number(flag("--jumps") ?? 6);
const WHEEL_PX = Number(flag("--wheel") ?? 200);
const TPS = Number(flag("--tps") ?? 30);
const GROW_WAIT_MS = Number(process.env.GROW_WAIT_S ?? 3600) * 1000;
const SETTLE_MS = Number(process.env.SETTLE_S ?? 10) * 1000;
const JUMP_TIMEOUT_MS = 5000;
const BUDGET_MS = 1000 / 120;
const VSYNC_MS = 1000 / 60;
const NOTCH_MS = 16;
if (SIZES.some((size) => !Number.isInteger(size) || size < 4) || STATES.some((s) => s !== "idle" && s !== "stream")) {
  console.error("usage: bun bench/chat-felt-scroll.bench.ts [--sizes 200,100000,1000000] [--states idle,stream]");
  process.exit(2);
}

const pct = (values: number[], p: number) =>
  values.length ? [...values].sort((a, b) => a - b)[Math.max(0, Math.ceil(values.length * p) - 1)]! : 0;
const r2 = (value: number) => Math.round(value * 100) / 100;

/// Starts reading every painted frame in the page: its begin, its main-thread time to the post-paint read, and the
/// long-animation-frame entries over the same span.
async function startFrames(page: Page) {
  await page.evaluate(() => {
    const probe = {
      frames: [] as [number, number, number][],
      loaf: [] as number[],
      stop: () => {},
      observer: undefined as PerformanceObserver | undefined,
    };
    (window as any).__felt = probe;
    // The frame's callbacks start at `entered`: from its begin to there the main thread had not reached it yet.
    let entered = 0;
    probe.stop = window.cmuxAfterPaint(
      (frame) => {
        const now = performance.now();
        probe.frames.push([frame, now - frame, now - entered]);
      },
      () => (entered = performance.now()),
    );
    try {
      probe.observer = new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) probe.loaf.push(entry.duration);
      });
      probe.observer.observe({ type: "long-animation-frame" });
    } catch {
      // No long-animation-frame in this Chromium: the rAF reads stand alone.
    }
  });
}
async function stopFrames(page: Page) {
  const { frames, loaf } = (await page.evaluate(() => {
    const probe = (window as any).__felt;
    probe.stop();
    probe.observer?.disconnect();
    return {
      frames: probe.frames as [number, number, number][],
      loaf: probe.loaf as number[],
    };
  })) as { frames: [number, number, number][]; loaf: number[] };
  // The first read's frame began before the wheel did; its work is the probe's own start.
  const work = frames.slice(1).map(([, ms]) => ms);
  const main = frames.slice(1).map(([, , ms]) => ms);
  const gaps = frames.slice(1).map(([at], index) => at - frames[index]![0]);
  return { work, main, gaps, loaf };
}

async function wheelFor(page: Page, ms: number, px: number) {
  const began = performance.now();
  while (performance.now() - began < ms) {
    await page.mouse.wheel(0, px);
    // fixed-wait: a notch a frame, as a trackpad's wheel events arrive.
    await page.waitForTimeout(NOTCH_MS);
  }
}

async function scroll(page: Page) {
  const box = (await page.locator(".acpmux-scroll").first().boundingBox())!;
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  // The probe's own floor: a second of frames with no input, before the wheel.
  await startFrames(page);
  // fixed-wait: one second of frames with nothing to do.
  await page.waitForTimeout(1000);
  const still = await stopFrames(page);
  const work: number[] = [];
  const main: number[] = [];
  const gaps: number[] = [];
  const loaf: number[] = [];
  for (let round = 0; round < ROUNDS; round++) {
    await startFrames(page);
    await wheelFor(page, (SCROLL_S * 1000) / 2, -WHEEL_PX);
    await wheelFor(page, (SCROLL_S * 1000) / 2, WHEEL_PX);
    const read = await stopFrames(page);
    work.push(...read.work);
    main.push(...read.main);
    gaps.push(...read.gaps);
    loaf.push(...read.loaf);
    // fixed-wait: the round's pages and settle finish before the next round.
    await page.waitForTimeout(500);
  }
  return {
    frames: work.length,
    work_p50: r2(pct(work, 0.5)),
    work_p99: r2(pct(work, 0.99)),
    work_max: r2(Math.max(0, ...work)),
    main_p50: r2(pct(main, 0.5)),
    main_p99: r2(pct(main, 0.99)),
    still_p50: r2(pct(still.work, 0.5)),
    still_p99: r2(pct(still.work, 0.99)),
    over_budget: work.filter((ms) => ms > BUDGET_MS).length,
    gap_p99: r2(pct(gaps, 0.99)),
    late: gaps.filter((ms) => ms > VSYNC_MS * 1.5).length,
    loaf: loaf.length,
    loaf_max: r2(Math.max(0, ...loaf)),
  };
}

/// Defines, in the page, whether the transcript viewport shows the end of the row holding `marker`.
function defineShows() {
  (window as any).__feltShows = (marker: string) => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
    if (!scroller) return false;
    const view = scroller.getBoundingClientRect();
    return [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")].some((row) => {
      if (!(row.textContent ?? "").includes(marker)) return false;
      const box = row.getBoundingClientRect();
      return box.height > 0 && box.bottom > view.top && box.bottom <= view.bottom + 2;
    });
  };
}

async function jumps(page: Page, marker: () => string) {
  const samples: {
    how: "click" | "end";
    ms: number | null;
    moved: number | null;
  }[] = [];
  const box = (await page.locator(".acpmux-scroll").first().boundingBox())!;
  for (let jump = 0; jump < JUMPS; jump++) {
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    // Far up, unmeasured: a person who read back a while.
    await wheelFor(page, 600, -1500);
    // fixed-wait: the history the wheel reached pages in and the Jump to latest button shows.
    await page.waitForTimeout(800);
    const target = marker();
    if (await page.evaluate((m) => (window as any).__feltShows(m), target))
      console.log(`  jump ${jump}: ${target} still shown after the wheel up`);
    let how: "click" | "end" = jump % 2 === 0 ? "click" : "end";
    const button = page.locator(".acpmux-jump-latest:not(.acpmux-jump-up)").first();
    const at = how === "click" ? await button.boundingBox().catch(() => null) : null;
    if (how === "click" && !at) {
      console.log(`  jump ${jump}: no Jump to latest button shown; pressing End`);
      how = "end";
    }
    await page.evaluate(
      ({ target, timeout }) => {
        const visible = (window as any).__feltShows as (m: string) => boolean;
        const probe = window as unknown as {
          __jump: { ms: number | null; moved: number | null } | null;
        };
        probe.__jump = null;
        const begin = (event: Event) => {
          removeEventListener("pointerdown", begin, true);
          removeEventListener("keydown", begin, true);
          const start = event.timeStamp;
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
          const from = scroller?.scrollTop;
          let moved: number | null = null;
          window.cmuxAfterPaint(() => {
            const ms = performance.now() - start;
            if (moved === null && scroller?.scrollTop !== from) moved = ms;
            if (visible(target)) {
              probe.__jump = { ms, moved: moved ?? ms };
              return false;
            }
            if (ms > timeout) {
              probe.__jump = { ms: null, moved };
              return false;
            }
            return true;
          });
        };
        addEventListener("pointerdown", begin, true);
        addEventListener("keydown", begin, true);
      },
      { target, timeout: JUMP_TIMEOUT_MS },
    );
    if (how === "click") {
      await page.mouse.move(at!.x + at!.width / 2, at!.y + at!.height / 2);
      await page.mouse.down();
      await page.mouse.up();
    } else {
      // The page focused, not the composer: End there goes to the latest message.
      await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
      await page.keyboard.press("End");
    }
    await page.waitForFunction(() => (window as any).__jump, null, {
      timeout: JUMP_TIMEOUT_MS + 5000,
    });
    const { ms, moved } = (await page.evaluate(() => (window as any).__jump)) as {
      ms: number | null;
      moved: number | null;
    };
    samples.push({
      how,
      ms: ms === null ? null : r2(ms),
      moved: moved === null ? null : r2(moved),
    });
    // fixed-wait: the jump's settle finishes before the next one.
    await page.waitForTimeout(300);
  }
  const shown = samples.filter((s) => s.ms !== null).map((s) => s.ms!);
  const moves = samples.filter((s) => s.moved !== null).map((s) => s.moved!);
  return {
    p50: r2(pct(shown, 0.5)),
    p95: r2(pct(shown, 0.95)),
    max: r2(Math.max(0, ...shown)),
    missed: samples.length - shown.length,
    moved_p50: r2(pct(moves, 0.5)),
    moved_p95: r2(pct(moves, 0.95)),
    samples,
  };
}

type Measured = {
  scroll: Awaited<ReturnType<typeof scroll>>;
  jump: Awaited<ReturnType<typeof jumps>>;
};

const pane = await servePane();
const results: Record<string, unknown>[] = [];
const base = new Map<string, Measured>();
try {
  for (const rows of SIZES) {
    const daemon = grownChatDaemon();
    const turns = Math.floor(rows / 2);
    const browser = await chromium.launch({
      headless: true,
      args: ["--process-per-site"],
    });
    try {
      const context = await browser.newContext({
        viewport: { width: 1200, height: 800 },
      });
      const page = await context.newPage();
      let crashed = false;
      page.on("crash", () => (crashed = true));
      await installPaintedFrames(page);
      await page.addInitScript(defineShows);
      await page.goto(daemon.url(pane.origin));
      await page.waitForFunction(() => document.body.textContent?.includes("Answer 1:"), null, { timeout: 180_000 });
      const cdp: CDPSession = await context.newCDPSession(page);
      // Grown live: the progress lines say where a chat that never finishes growing stopped.
      const began = performance.now();
      const heapMb = async () =>
        Math.round(((await cdp.send("Runtime.getHeapUsage")) as { usedSize: number }).usedSize / 2 ** 20);
      const progress = setInterval(() => {
        void heapMb()
          .then((mb) =>
            console.log(
              `  ${rows}: growing, ${daemon.records.length} records sent in ${((performance.now() - began) / 1000).toFixed(0)} s, page heap ${mb} MB`,
            ),
          )
          .catch(() => console.log(`  ${rows}: growing, the page does not answer`));
      }, 30_000);
      let grown = false;
      try {
        await daemon.grow(turns);
        await page.waitForFunction((text) => document.body.textContent?.includes(text), daemon.lastAnswer(turns), {
          timeout: GROW_WAIT_MS,
          polling: 1000,
        });
        grown = true;
      } catch (error) {
        console.log(
          `  ${rows}: NOT LOADED after ${((performance.now() - began) / 1000).toFixed(0)} s: ${String(error).split("\n")[0]}; ` +
            `crashed ${crashed}, ${daemon.records.length} records sent, ${daemon.dropped()} dropped`,
        );
      } finally {
        clearInterval(progress);
      }
      if (!grown && process.env.GROW_DIAG)
        console.log(
          `  ${rows}: page shows: ${await page
            .evaluate(() =>
              (document.body.textContent ?? "")
                .match(/Grown (question|answer) \d+/g)
                ?.slice(-6)
                .join(" | "),
            )
            .catch((error) => String(error))}`,
        );
      if (!grown) {
        perfRow({
          name: `chat_felt.scroll.${rows}.not_loaded`,
          p95: 1,
          unit: "launches",
          target: 0,
        });
        results.push({ rows, loaded: false });
        continue;
      }
      const growS = (performance.now() - began) / 1000;
      console.log(`  ${rows}: grew ${turns} turns live in ${growS.toFixed(1)} s, page heap ${await heapMb()} MB`);
      // fixed-wait: the grow's collections and late layout finish before the measured input.
      await page.waitForTimeout(SETTLE_MS);
      for (const state of STATES) {
        const streaming = state === "stream" ? daemon.stream(TPS) : undefined;
        if (streaming) {
          await page.waitForFunction((text) => document.body.textContent?.includes(text), streaming.marker, {
            timeout: 60_000,
          });
        }
        const scrolled = await scroll(page);
        const jumped = await jumps(page, () => streaming?.marker ?? daemon.lastAnswer(turns));
        streaming?.stop();
        const measured: Measured = { scroll: scrolled, jump: jumped };
        if (!base.has(state)) base.set(state, measured);
        const ref = base.get(state)!;
        const ratio = (a: number, b: number) => r2(a / Math.max(b, 0.01));
        const workRatio = ratio(scrolled.work_p99, ref.scroll.work_p99);
        const jumpRatio = ratio(jumped.p95, ref.jump.p95);
        console.log(
          `${rows} rows ${state}: scroll ${scrolled.frames} frames, work p50 ${scrolled.work_p50} p99 ${scrolled.work_p99} max ` +
            `${scrolled.work_max} ms (main-thread part p50 ${scrolled.main_p50} p99 ${scrolled.main_p99}; no-input floor p50 ` +
            `${scrolled.still_p50} p99 ${scrolled.still_p99}), over 8.33 ms ${scrolled.over_budget}, gap p99 ${scrolled.gap_p99} ms, late ${scrolled.late}, ` +
            `long frames ${scrolled.loaf} (max ${scrolled.loaf_max} ms); jump to bottom p50 ${jumped.p50} p95 ${jumped.p95} max ` +
            `${jumped.max} ms (first moved p50 ${jumped.moved_p50} p95 ${jumped.moved_p95}), missed ${jumped.missed} ` +
            `[${jumped.samples.map((s) => `${s.how} ${s.moved ?? "-"}/${s.ms ?? "missed"}`).join(", ")}]` +
            (ref === measured ? " (base)" : `; x base: work p99 ${workRatio}, jump p95 ${jumpRatio}`),
        );
        const row = `chat_felt.scroll.${rows}.${state}`;
        perfRow({
          name: `${row}_frame_work_p99`,
          p50: scrolled.work_p50,
          p95: scrolled.work_p99,
          target: BUDGET_MS,
        });
        perfRow({
          name: `${row}_over_budget_frames`,
          p95: scrolled.over_budget,
          unit: "frames",
          target: 0,
        });
        perfRow({ name: `${row}_gap_p99`, p95: scrolled.gap_p99 });
        perfRow({
          name: `${row}_late_frames`,
          p95: scrolled.late,
          unit: "frames",
          target: 0,
        });
        perfRow({
          name: `${row}_long_frames`,
          p95: scrolled.loaf,
          unit: "frames",
          target: 0,
        });
        perfRow({
          name: `${row}_jump_bottom`,
          p50: jumped.p50,
          p95: jumped.p95,
          target: TARGET_MS.response,
        });
        perfRow({
          name: `${row}_jump_first_move`,
          p50: jumped.moved_p50,
          p95: jumped.moved_p95,
          target: TARGET_MS.response,
        });
        perfRow({
          name: `${row}_frame_main_p99`,
          p50: scrolled.main_p50,
          p95: scrolled.main_p99,
          target: BUDGET_MS,
        });
        perfRow({
          name: `${row}_jump_missed`,
          p95: jumped.missed,
          unit: "jumps",
          target: 0,
        });
        if (ref !== measured) {
          perfRow({
            name: `${row}_frame_work_p99_ratio`,
            p95: workRatio,
            unit: "x",
          });
          perfRow({
            name: `${row}_jump_bottom_ratio`,
            p95: jumpRatio,
            unit: "x",
          });
        }
        results.push({
          rows,
          state,
          grow_s: Math.round(growS),
          scroll: scrolled,
          jump: jumped,
        });
        // fixed-wait: the streamed turn's end settles before the next state.
        await page.waitForTimeout(2000);
      }
      const asks = [...daemon.asked].map(([method, { n, ms }]) => `${method} ${n}x ${Math.round(ms)} ms`).join(", ");
      console.log(`  ${rows}: daemon asks ${asks}`);
    } finally {
      await browser.close();
      await daemon.stop();
    }
  }
  console.log(`CHAT-FELT-SCROLL ${JSON.stringify(results)}`);
} finally {
  pane.stop();
}

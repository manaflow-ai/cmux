// l10n-allow-file: bench output labels, not shipped UI.
// Scrolling up a long agent chat and back down to where the reader was (Leo, 2026-11-29: "i scroll up, i scroll
// down, stuff disappears and reappears and forgets where things were"). The production pane (unminified, React
// Compiler on) in Chromium against the in-page mock daemon, a chat of TURNS turns (`loadSeed`). The wheel goes
// up STEPS steps of STEP px, then down the same steps, one per settled frame. Counted, not timed:
//   renders   component renders React committed per wheel step, up pass and down pass (bench/renderCounts.ts)
//   mounts    component mounts per step: in the down pass these are rows the reader already saw built again
//   again     `.acpmux-row` elements added for a row id the DOM already held once in the run (a row let go
//             and built again cold), per pass
//   blank     painted frames whose view has a band no row covers (more than 40 px: the turn gap token is 32), per pass
//   plain     painted frames x code cards in view still drawn as plain lines (highlight not painted), per pass
//   jumps     SCROLL=top: per step, how far the row at the view's top third moved beyond the px the step asked for
//             (what a reader sees as a jump), summed and max per pass
//   drift     after the round trip: the anchor row's offset from the view's top against where it was (px), and
//             scrollTop against where it was
//   TURNS=1000 STEPS=60 STEP=120 bun bench/transcript-scroll-roundtrip.bench.ts
/// <reference types="bun" />
import path from "node:path";
import type { Page } from "playwright";
import { chromium, webkit } from "./browsers";
import { servePane } from "./composer-arms";
import { devHighlightWorker } from "../test/support/devHighlightWorker";
import {
  addRenderCountProbe,
  formatRenderCounts,
  perEvent,
  renderCountsReset,
  renderCountsTake,
  type RenderCounts,
} from "./renderCounts";

const TURNS = Number(process.env.TURNS ?? 1000);
const STEPS = Number(process.env.STEPS ?? 60);
const STEP = Number(process.env.STEP ?? 120);
const LIGHT = process.env.LIGHT === "1";
/// Uncounted round trips first: a measured trip over rows already drawn once tells first-visit corrections
/// (estimates replaced by drawn heights) from heights the caches lost.
const WARMUP = Number(process.env.WARMUP ?? 0);
/// BROWSER=webkit: Playwright's WebKit, the engine the Mac app's WKWebView runs; default Chromium.
const BROWSER = process.env.BROWSER === "webkit" ? "webkit" : "chromium";
/// STREAM=1: a reply streams into the chat's last turn through the mock daemon for the whole counted window
/// (round trip, then a HOLD_MS still read while it goes on), as when Leo scrolls a chat whose agent is writing.
const STREAM = process.env.STREAM === "1";
/// TRACE=1: both passes print scrollTop, the distance from the end and the anchor row place per step.
const TRACE = process.env.TRACE === "1";
const HOLD_MS = Number(process.env.HOLD_MS ?? 3000);
/// SCROLL=top: each step writes scrollTop by STEP px instead of a wheel event, so both passes cover the same
/// distance in every engine (a headless WebKit wheel moves less than its delta), and each step reports the
/// reader-visible jump: how far the row at the view's top third moved beyond the STEP px the reader asked for.
const SCROLL_TOP = process.env.SCROLL === "top";
const webviews = path.resolve(import.meta.dir, "..");

export type RoundTrip = {
  up: RenderCounts;
  down: RenderCounts;
  againUp: number;
  againDown: number;
  blankUp: number;
  blankDown: number;
  plainUp: number;
  plainDown: number;
  anchorDrift: number | null;
  scrollDrift: number;
  movedPx: number;
  /// STREAM=1: renders and remounts while the view holds still, scrolled up, and the reply streams below it.
  hold?: RenderCounts;
  againHold?: number;
  blankHold?: number;
  holdDrift?: number | null;
  deltas?: number;
  /// SCROLL=top: per-step reader-visible jumps of the top-third row, per pass.
  jumpUp?: { steps: number; jumpSum: number; jumpMax: number; jumpSteps: number };
  jumpDown?: { steps: number; jumpSum: number; jumpMax: number; jumpSteps: number };
};

// fixed-wait: a wheel event has no completion signal; two frames and a task after it are the settle.
const settle = (page: Page, ms = 0) =>
  page.evaluate(
    (ms) =>
      new Promise<void>((resolve) =>
        setTimeout(
          () =>
            requestAnimationFrame(() =>
              requestAnimationFrame(() => {
                const channel = new MessageChannel();
                channel.port1.onmessage = () => resolve();
                channel.port2.postMessage(0);
              }),
            ),
          ms,
        ),
      ),
    ms,
  );

const settleScroll = async (page: Page) => {
  const offset = () => page.evaluate(() => document.querySelector(".acpmux-scroll")!.scrollTop);
  for (let last = await offset(), i = 0; i < 50; i += 1) {
    await settle(page, 30);
    const now = await offset();
    if (now === last) return;
    last = now;
  }
};

/// Installs the per-frame watch: rows mounted again by id and uncovered bands of the view, by phase.
const watch = (page: Page) =>
  page.evaluate(() => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const holder = window as unknown as { __rt: unknown };
    const state = {
      phase: "idle",
      again: {} as Record<string, number>,
      blank: {} as Record<string, number>,
      gaps: {} as Record<string, number>,
      plain: {} as Record<string, number>,
    };
    holder.__rt = state;
    const seen = new Set<string>(
      [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")].map((row) => row.dataset.rowId ?? ""),
    );
    new MutationObserver((records) => {
      for (const record of records)
        for (const node of record.addedNodes)
          if (node instanceof HTMLElement && node.classList.contains("acpmux-row")) {
            const id = node.dataset.rowId ?? "";
            if (seen.has(id)) state.again[state.phase] = (state.again[state.phase] ?? 0) + 1;
            seen.add(id);
          }
    }).observe(scroller, { childList: true, subtree: true });
    const frame = () => {
      const edge = scroller.getBoundingClientRect();
      const boxes = [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")]
        .map((row) => row.getBoundingClientRect())
        .filter((box) => box.height > 0 && box.bottom > edge.top && box.top < edge.bottom)
        .sort((a, b) => a.top - b.top);
      // The tallest band of the view no row covers (gaps up to 40 px are spacing: the turn gap token is 32).
      let reach = edge.top;
      let worst = 0;
      for (const box of boxes) {
        worst = Math.max(worst, box.top - reach);
        reach = Math.max(reach, box.bottom);
      }
      // The latest row's end may sit above the view's bottom (the composer's room), so the bottom edge counts
      // only when rows continue below it.
      if (boxes.length === 0) worst = edge.height;
      // Code cards in view still drawn as plain lines: the highlight has not painted (again) yet.
      for (const card of scroller.querySelectorAll<HTMLElement>(".cv-codeblock")) {
        const box = card.getBoundingClientRect();
        if (box.bottom <= edge.top || box.top >= edge.bottom) continue;
        if (card.querySelector(".cv-codeblock__body:not(.selectable)"))
          state.plain[state.phase] = (state.plain[state.phase] ?? 0) + 1;
      }
      if (worst > 40) {
        state.blank[state.phase] = (state.blank[state.phase] ?? 0) + 1;
        const bucket = `${state.phase}:${Math.min(800, Math.round(worst / 8) * 8)}`;
        (state as any).gaps[bucket] = ((state as any).gaps[bucket] ?? 0) + 1;
      }
      requestAnimationFrame(frame);
    };
    requestAnimationFrame(frame);
  });

/// The row at the view's top third and its offset from the view's top.
const anchor = (page: Page) =>
  page.evaluate(() => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const edge = scroller.getBoundingClientRect();
    const line = edge.top + edge.height / 3;
    for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) {
      const box = row.getBoundingClientRect();
      if (box.top <= line && box.bottom > line)
        return { id: row.dataset.rowId ?? "", top: box.top - edge.top, scrollTop: scroller.scrollTop };
    }
    return { id: "", top: 0, scrollTop: scroller.scrollTop };
  });

const rowTop = (page: Page, id: string) =>
  page.evaluate((id) => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const row = scroller.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(id)}"]`);
    return row ? row.getBoundingClientRect().top - scroller.getBoundingClientRect().top : null;
  }, id);

const setPhase = (page: Page, phase: string) =>
  page.evaluate((phase) => {
    (window as unknown as { __rt: { phase: string } }).__rt.phase = phase;
  }, phase);

const phaseCounts = (page: Page) =>
  page.evaluate(
    () =>
      (
        window as unknown as {
          __rt: { again: Record<string, number>; blank: Record<string, number>; plain: Record<string, number> };
        }
      ).__rt,
  );

/// TRACE=1: the transcript's own scroll writes since the last take, by writer and px moved
/// (conversation/scrollController.ts `__cmuxScrollTrace`).
async function writesTake(page: Page, pass: string): Promise<void> {
  const by = await page.evaluate(() => {
    const log =
      (globalThis as { __cmuxScrollTrace?: { writer: string; from: number; to: number }[] }).__cmuxScrollTrace ?? [];
    const out: Record<string, { n: number; px: number }> = {};
    for (const w of log.splice(0)) {
      const e = (out[w.writer] ??= { n: 0, px: 0 });
      e.n += 1;
      e.px += w.to - w.from;
    }
    return out;
  });
  for (const [writer, e] of Object.entries(by)) console.log(`WRITES ${pass} ${writer} n=${e.n} px=${Math.round(e.px)}`);
}

/// TRACE=1: one line per wheel step: scrollTop, the distance from the end, and the anchor row's place.
async function trace(page: Page, pass: string, i: number, anchor: string): Promise<void> {
  const where = await page.evaluate(() => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    return { top: scroller.scrollTop, height: scroller.scrollHeight, client: scroller.clientHeight };
  });
  const at = await rowTop(page, anchor);
  console.log(
    `TRACE ${pass} ${i} scrollTop=${Math.round(where.top)} height=${Math.round(where.height)}` +
      ` fromEnd=${Math.round(where.height - where.client - where.top)} anchor=${at === null ? "unmounted" : Math.round(at)}`,
  );
}

/// One step of dy px: a wheel event, or (SCROLL=top) a scrollTop write. Returns the reader-visible jump in px
/// (the top-third row's move minus the move the step asked for, clamped at the ends), or null when no row
/// stays mounted across the step.
async function step(page: Page, dy: number, jumps: number[]): Promise<void> {
  const before = await anchor(page);
  const asked = await page.evaluate(
    ({ dy, write }) => {
      const s = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const to = Math.max(0, Math.min(s.scrollHeight - s.clientHeight, s.scrollTop + dy));
      const asked = to - s.scrollTop;
      if (write) s.scrollTop = to;
      return asked;
    },
    { dy, write: SCROLL_TOP },
  );
  if (!SCROLL_TOP) await page.mouse.wheel(0, dy);
  await settle(page);
  if (!SCROLL_TOP || !before.id) return;
  const after = await rowTop(page, before.id);
  if (after !== null) jumps.push(after - before.top + asked);
}

const jumpStats = (jumps: number[]) => {
  const abs = jumps.map(Math.abs);
  return {
    steps: jumps.length,
    jumpSum: Math.round(abs.reduce((a, b) => a + b, 0)),
    jumpMax: Math.round(Math.max(0, ...abs)),
    jumpSteps: abs.filter((j) => j > 2).length,
  };
};

export async function roundTrip(
  options: { turns?: number; steps?: number; step?: number; light?: boolean } = {},
  releases: (() => unknown)[] = [],
): Promise<RoundTrip> {
  const turns = options.turns ?? TURNS;
  const steps = options.steps ?? STEPS;
  const stepPx = options.step ?? STEP;
  // The pane served over http starts no highlight worker (usesHighlightWorker): Pierre's own worker stands in,
  // so code cards highlight as in the app and `plain` counts frames a card drew before its highlight.
  const port = await servePane(webviews, { unminified: true, plugins: [devHighlightWorker()] }, releases);
  const browser = await (BROWSER === "webkit" ? webkit : chromium).launch({ headless: true });
  releases.push(() => browser.close());
  const page = await (await browser.newContext({ viewport: { width: 1200, height: 800 } })).newPage();
  await addRenderCountProbe(page);
  page.on("pageerror", (error) => console.error(`page error: ${error.message}`));
  await page.goto(`http://127.0.0.1:${port}/?mock`);
  await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
  const seeded = (await page.evaluate(
    ({ count, light }) => (window as any).cmuxAcpmuxDebug.loadSeed(count, { light }),
    { count: turns, light: options.light ?? LIGHT },
  )) as Record<string, unknown>;
  if (seeded.error) throw new Error(`loadSeed: ${String(seeded.error)}`);
  await page.locator(".acpmux-row").first().waitFor({ timeout: 30_000 });
  await settle(page, 1500); // fixed-wait: the open's read-ahead and fonts land first.
  await page.locator(".acpmux-scroll").hover();
  // Leave the followed end first, outside the counted window.
  await page.mouse.wheel(0, -40);
  await settleScroll(page);
  for (let round = 0; round < WARMUP; round += 1)
    for (const dir of [-1, 1])
      for (let i = 0; i < steps; i += 1) {
        await step(page, dir * stepPx, []);
      }
  await settleScroll(page);
  await watch(page);
  if (STREAM) {
    const started = (await page.evaluate(
      (seconds) => (window as any).cmuxAcpmuxDebug.loadStreamStart({ seconds }),
      // A step takes up to ~400 ms in headless WebKit (its round trip outlived a 120 ms-per-step stream, HOLD saw
      // deltas=0): the reply keeps streaming through the hold in every engine.
      Number(process.env.STREAM_SECONDS ?? Math.ceil((HOLD_MS + steps * 2 * 400) / 1000) + 10),
    )) as Record<string, unknown>;
    if (started.error) throw new Error(`loadStreamStart: ${String(started.error)}`);
    await settle(page, 300); // fixed-wait: the turn's first rows land below before the counted window.
  }
  const start = await anchor(page);
  if (TRACE) await page.evaluate(() => ((globalThis as { __cmuxScrollTrace?: unknown[] }).__cmuxScrollTrace = []));

  await setPhase(page, "up");
  await renderCountsReset(page);
  const jumpsUp: number[] = [];
  for (let i = 0; i < steps; i += 1) {
    await step(page, -stepPx, jumpsUp);
    if (TRACE) await trace(page, "up", i, start.id);
  }
  await settleScroll(page);
  const up = await renderCountsTake(page);
  if (TRACE) await writesTake(page, "up");
  const top = await page.evaluate(() => document.querySelector(".acpmux-scroll")!.scrollTop);

  await setPhase(page, "down");
  await renderCountsReset(page);
  const jumpsDown: number[] = [];
  for (let i = 0; i < steps; i += 1) {
    await step(page, stepPx, jumpsDown);
    if (TRACE) await trace(page, "down", i, start.id);
  }
  await settleScroll(page);
  const down = await renderCountsTake(page);
  if (TRACE) await writesTake(page, "down");
  const end = await anchor(page);
  const back = await rowTop(page, start.id);
  let hold: RenderCounts | undefined;
  let holdDrift: number | null | undefined;
  let deltas: number | undefined;
  if (STREAM) {
    await setPhase(page, "hold");
    const before = await anchor(page);
    await renderCountsReset(page);
    const deltasAt = () => page.evaluate(() => (window as any).__cmuxStreamDeltas?.() ?? 0);
    const first = await deltasAt();
    await settle(page, HOLD_MS);
    hold = await renderCountsTake(page);
    if (TRACE) await writesTake(page, "hold");
    deltas = (await deltasAt()) - first;
    if (process.env.WHERE === "1")
      console.log(
        "WHERE " +
          JSON.stringify(
            await page.evaluate(() => {
              const sc = document.querySelector<HTMLElement>(".acpmux-scroll")!;
              const v = sc.getBoundingClientRect();
              const rows = [...document.querySelectorAll<HTMLElement>(".acpmux-row")];
              return {
                scrollTop: sc.scrollTop,
                fromEnd: sc.scrollHeight - sc.clientHeight - sc.scrollTop,
                view: [Math.round(v.top), Math.round(v.bottom)],
                mounted: rows.length,
                last: rows.slice(-4).map((r) => {
                  const b = r.getBoundingClientRect();
                  return [r.dataset.rowId ?? r.id, r.className.slice(0, 60), Math.round(b.top), Math.round(b.bottom)];
                }),
              };
            }),
          ),
      );
    const after = await rowTop(page, before.id);
    holdDrift = after === null ? null : Math.round((after - before.top) * 10) / 10;
  }
  await setPhase(page, "idle");
  const counts = await phaseCounts(page);
  if (process.env.GAPS === "1") console.log(`GAPS ${JSON.stringify((counts as any).gaps)}`);
  return {
    up: perEvent(up, steps),
    down: perEvent(down, steps),
    againUp: counts.again.up ?? 0,
    againDown: counts.again.down ?? 0,
    blankUp: counts.blank.up ?? 0,
    blankDown: counts.blank.down ?? 0,
    plainUp: counts.plain.up ?? 0,
    plainDown: counts.plain.down ?? 0,
    anchorDrift: back === null ? null : Math.round((back - start.top) * 10) / 10,
    scrollDrift: Math.round((end.scrollTop - start.scrollTop) * 10) / 10,
    movedPx: Math.round(start.scrollTop - top),
    hold: hold && perEvent(hold, 1),
    againHold: counts.again.hold ?? 0,
    blankHold: counts.blank.hold ?? 0,
    holdDrift,
    deltas,
    jumpUp: SCROLL_TOP ? jumpStats(jumpsUp) : undefined,
    jumpDown: SCROLL_TOP ? jumpStats(jumpsDown) : undefined,
  };
}

if (import.meta.main) {
  const releases: (() => unknown)[] = [];
  try {
    const result = await roundTrip({}, releases);
    console.log(formatRenderCounts(`up (per ${STEP}px wheel, ${TURNS} turns)`, result.up));
    console.log(formatRenderCounts(`down (per ${STEP}px wheel, ${TURNS} turns)`, result.down));
    console.log(
      `ROUNDTRIP browser=${BROWSER} stream=${STREAM ? 1 : 0} turns=${TURNS} steps=${STEPS} step=${STEP} warmup=${WARMUP} moved_px=${result.movedPx}` +
        ` renders_up=${result.up.renders} renders_down=${result.down.renders}` +
        ` mounts_up=${result.up.mounts} mounts_down=${result.down.mounts}` +
        ` again_up=${result.againUp} again_down=${result.againDown}` +
        ` blank_up=${result.blankUp} blank_down=${result.blankDown}` +
        ` plain_code_frames_up=${result.plainUp} plain_code_frames_down=${result.plainDown}` +
        ` anchor_drift_px=${result.anchorDrift} scroll_drift_px=${result.scrollDrift}`,
    );
    if (result.jumpUp && result.jumpDown)
      console.log(
        `JUMPS browser=${BROWSER} stream=${STREAM ? 1 : 0}` +
          ` up_sum_px=${result.jumpUp.jumpSum} up_max_px=${result.jumpUp.jumpMax} up_steps_over_2px=${result.jumpUp.jumpSteps}/${result.jumpUp.steps}` +
          ` down_sum_px=${result.jumpDown.jumpSum} down_max_px=${result.jumpDown.jumpMax} down_steps_over_2px=${result.jumpDown.jumpSteps}/${result.jumpDown.steps}`,
      );
    if (result.hold) {
      console.log(formatRenderCounts(`hold (${HOLD_MS} ms still while streaming)`, result.hold));
      if (process.env.WHY === "1") {
        const top = (m: Record<string, number>) =>
          Object.entries(m)
            .sort((a, b) => b[1] - a[1])
            .slice(0, 120);
        for (const [k, v] of top(result.hold.why)) console.log(`WHY ${v} ${k}`);
        for (const [k, v] of top(result.hold.starts)) console.log(`START ${v} ${k.slice(0, 300)}`);
      }
      console.log(
        `HOLD browser=${BROWSER} ms=${HOLD_MS} deltas=${result.deltas} renders=${result.hold.renders}` +
          ` renders_per_delta=${result.deltas ? Math.round((result.hold.renders / result.deltas) * 100) / 100 : "n/a"}` +
          ` mounts=${result.hold.mounts} again=${result.againHold} blank=${result.blankHold} anchor_drift_px=${result.holdDrift}`,
      );
    }
  } finally {
    for (const release of releases.reverse()) await release();
  }
}

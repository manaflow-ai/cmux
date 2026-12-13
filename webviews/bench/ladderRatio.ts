// The stress ladder's judged number (bench/sim-ladder.bench.ts): what one more item costs at the top rung against at the
// middle one. Its own module so a test imports it without running the bench.
/// The per-item cost under which a marginal is noise on a shared runner: both marginals under it read flat (1.0).
export const FLOOR = {
  cpu_ms_per_s: 0.5,
  cpu_window_ms_per_s: 0.5,
  script_ms_per_s: 0.25,
  pss_mb: 0.5,
  heap_mb: 0.5,
} as const;
const FRAME_FLOOR_MS = 16.7;
export type Metric = keyof typeof FLOOR | "frame_p95_ms";
export type Sample = Record<Metric, number>;

/// The marginal ratio of one metric over three rungs (pure; exported for the test).
export function marginalRatio(metric: Metric, rungs: number[], values: number[]): number {
  const [lo, mid, top] = rungs as [number, number, number];
  const [a, b, c] = values as [number, number, number];
  if (metric === "frame_p95_ms") return c / Math.max(b, FRAME_FLOOR_MS);
  const floor = FLOOR[metric];
  const low = (b - a) / (mid - lo);
  const high = (c - b) / (top - mid);
  if (Math.abs(low) < floor && Math.abs(high) < floor) return 1;
  return high / Math.max(low, floor);
}

/// How many standard errors either side of a marginal its interval spans (about 95 %).
export const SIGMAS = 2;

/// The judged ratio's bound (sim_ladder.ratio_max, NOW's sim_ladder_marginal_ratio_max): a ladder is flat when its
/// interval's high end reads at most this.
export const BOUND = 1.2;

/// The rung standard error (ms/s) a rung is read to (sim-ladder.bench.ts CPU_WINDOWS_MAX reads a noisier rung longer).
/// The lowest rung: two rungs' errors in quadrature over the narrowest span, times SIGMAS, at most FLOOR per item, so
/// the low marginal resolves its floor. A higher rung enters the top marginal, whose high end is the judged one: with
/// the low marginal under the floor the interval's high end is (high + SIGMAS se) / FLOOR, so a flat ladder at half the
/// floor per item (tabs read 0.15-0.3 ms/s per tab over eight runs, 11-29) reads under BOUND with one more se of its own
/// noise to spare: (BOUND - 1/2) FLOOR over the top span, at SIGMAS + 1 errors of two rungs in quadrature. At 10/50/100
/// that is 7.1 ms/s at x10 and 4.1 at x50 and x100; 9 windows of tabs read 3.8-9.9 (a window's spread 15-30 ms/s).
/// It reads longer, never differently: the point ratio and the interval's formula are as before.
export function rungSeTarget(metric: keyof typeof FLOOR, rungs: number[], rung = rungs[rungs.length - 1]!): number {
  const spans = rungs.slice(1).map((r, i) => r - rungs[i]!);
  if (rung === rungs[0]) return (FLOOR[metric] * Math.min(...spans)) / (SIGMAS * Math.SQRT2);
  return ((BOUND - 0.5) * FLOOR[metric] * spans[spans.length - 1]!) / ((SIGMAS + 1) * Math.SQRT2);
}

/// The two marginals (cost per item over the low span, then over the high span) and their standard errors, from each
/// rung's standard error (cpu_window_ms_per_s: its whole cycles' jackknife, or its windows' spread over sqrt(n); cpu_ms_per_s:
/// leastSe of its windows).
export function marginals(rungs: number[], values: number[], se: number[]) {
  const [lo, mid, top] = rungs as [number, number, number];
  const [a, b, c] = values as [number, number, number];
  const [ea, eb, ec] = se as [number, number, number];
  return {
    low: (b - a) / (mid - lo),
    high: (c - b) / (top - mid),
    lowSe: Math.hypot(ea, eb) / (mid - lo),
    highSe: Math.hypot(eb, ec) / (top - mid),
  };
}

/// The standard error of the least of `xs` (cpu_ms_per_s: the quietest window), by the jackknife: dropping one sample
/// moves the least only when it is the least, to the second least, so the error is (n - 1) / n of that gap. The windows'
/// spread over sqrt(n) is the error of their mean, not of their least: on a ladder whose windows alternate quiet and GC
/// bursts (chats: 67 .. 284 ms/s) it put a 26 ms/s error on a least known to a few. Under two samples: null (none).
export function leastSe(xs: number[]): number | null {
  if (xs.length < 2) return null;
  const [first, second] = [...xs].sort((a, b) => a - b) as [number, number];
  return ((xs.length - 1) / xs.length) * (second - first);
}

/// Whether a fixed-window rung reads 3 more windows: either CPU reading's standard error over the rung's target. The
/// mean's (cpu_window_ms_per_s: spread over sqrt(n)) and the least's (cpu_ms_per_s: leastSe) are both judged, so both
/// are read down: on 12-01 the 10/50/100 tabs ladder read every mean on target and its least windows' gap left
/// tabs.cpu_ms_per_s in -1.54 .. 1.62 (sim_ladder.ratio_max 1.62, against 1.00 for every other metric).
export function windowsShort(
  windows: number[],
  target: number,
): { mean: number; least: number | null; short: boolean } {
  const n = windows.length;
  const avg = windows.reduce((x, y) => x + y, 0) / n;
  const mean = Math.sqrt(windows.reduce((x, y) => x + (y - avg) ** 2, 0) / Math.max(1, n - 1) / n);
  const least = leastSe(windows);
  return { mean, least, short: mean > target || (least !== null && least > target) };
}

/// The interval marginalRatio's number sits in when each marginal may lie SIGMAS standard errors either side: the same
/// formula (high / max(low, FLOOR)) at the interval's corners. It never changes the ratio; the bench prints it, with
/// FLOOR, beside the ratio, so a ratio that two noises made reads as one.
export function ratioInterval(metric: keyof typeof FLOOR, rungs: number[], values: number[], se: number[]) {
  const { low, high, lowSe, highSe } = marginals(rungs, values, se);
  const floor = FLOOR[metric];
  const corners = [low - SIGMAS * lowSe, low + SIGMAS * lowSe].flatMap((l) =>
    [high - SIGMAS * highSe, high + SIGMAS * highSe].map((h) => h / Math.max(l, floor)),
  );
  return { lo: Math.min(...corners), hi: Math.max(...corners), low, high, lowSe, highSe, floor };
}

/// A cumulative reading (renderer CPU ms, ScriptDuration s) at time t, linear between the two samples around it; past
/// either end, the end sample. `times` ascending.
export function interpolate(times: number[], values: number[], t: number): number {
  if (!times.length) return 0;
  if (t <= times[0]!) return values[0]!;
  for (let i = 1; i < times.length; i += 1) {
    if (t <= times[i]!) {
      const span = times[i]! - times[i - 1]!;
      const f = span > 0 ? (t - times[i - 1]!) / span : 1;
      return values[i - 1]! + f * (values[i]! - values[i - 1]!);
    }
  }
  return values[values.length - 1]!;
}

/// A rate over whole collection cycles. The chats share one V8 heap, whose major collection costs CPU in step with the
/// heap (x10 at 190 MB about 1.3 s, x50 at 830 MB about 5.9 s) and comes every 8-20 s: a fixed window holds one or two
/// of them by phase, so its reading swings by a collection over the window. From the end of one major collection to
/// the end of a later one is a whole number of cycles (each cycle's marking, its pause and the sweeping after), so the
/// reading counts every collection once, at the heap's own rate.
///   bounds  the major collections' end times, ascending (the same clock as `times`)
///   times, values  a cumulative reading's samples (CPU ms, script ms), ascending in time
/// Returns the rate (value per unit of time) over bounds[0] .. bounds[last], the cycles it spans, and its standard
/// error: the jackknife of the ratio of sums over the cycles (each cycle left out in turn), null under two cycles.
export function cycleRate(bounds: number[], times: number[], values: number[]) {
  const at = bounds.map((t) => interpolate(times, values, t));
  const cycles = bounds.length - 1;
  if (cycles < 1) return null;
  const cost = Array.from({ length: cycles }, (_, i) => at[i + 1]! - at[i]!);
  const span = Array.from({ length: cycles }, (_, i) => bounds[i + 1]! - bounds[i]!);
  const sumCost = cost.reduce((a, b) => a + b, 0);
  const sumSpan = span.reduce((a, b) => a + b, 0);
  const rate = sumCost / sumSpan;
  let se: number | null = null;
  if (cycles >= 2) {
    const loo = cost.map((c, i) => (sumCost - c) / (sumSpan - span[i]!));
    const mean = loo.reduce((a, b) => a + b, 0) / cycles;
    se = Math.sqrt(((cycles - 1) / cycles) * loo.reduce((a, b) => a + (b - mean) ** 2, 0));
  }
  return { rate, se, cycles, span: sumSpan, perCycle: cost.map((c, i) => c / span[i]!) };
}

/// Where the steady cycles start among the collection ends: the index of the first end a rate should count from. The
/// bench forces a collection after each rung's load (measure(), to clear the load's garbage), and V8 sets the next
/// allocation limit tight over the live heap after a forced one, so the next collections come early: chats x100
/// collected from 1567-1570 MB about 43 s apart (about 9.6 s of CPU each, 224-290 ms/s) and, once V8 had grown the
/// limit, from 1597-1605 MB about 200 s apart (about 19 s each, 92-98 ms/s), in four of five x50/x100 rungs (local runs,
/// 11-26). One such cycle alone at the top rung reads +150 ms/s, a ratio of 6 at the floor. A leading cycle shorter than
/// half the one after it is one of those and is left out, while at least one cycle stays; every collection between the
/// ends kept still counts once.
export function steadyStart(bounds: number[]): number {
  let i = 0;
  while (bounds.length - i > 2 && bounds[i + 1]! - bounds[i]! < 0.5 * (bounds[i + 2]! - bounds[i + 1]!)) i += 1;
  return i;
}

/// Two major collections less than this apart (microseconds) are one episode, and a cycle ends at the episode's last:
/// V8 often follows a collection with another within a second (chats x10: ends at 6.1 and 6.8 s), and a 0.7 s "cycle"
/// between them, read alone, is all collection (1194 ms/s against 77 for the next). The span between episodes still
/// holds every collection; only where a cycle may end moves.
export const EPISODE_GAP_US = 3_000_000;

/// The end times of one isolate's major collection episodes from trace events (MajorGC, `ts`/`dur` in microseconds):
/// the isolate is the one whose collections saw the largest heap (the chats' shared one). Collections that start less
/// than `gapUs` after the previous one ended join its episode.
export function majorGcEnds(
  events: { pid: number; ts: number; dur: number; heapBefore: number }[],
  gapUs = EPISODE_GAP_US,
) {
  if (!events.length) return { pid: null as number | null, ends: [] as number[], heaps: [] as number[] };
  const pid = [...events].sort((a, b) => b.heapBefore - a.heapBefore)[0]!.pid;
  const mine = events.filter((e) => e.pid === pid).sort((a, b) => a.ts - b.ts);
  // heaps: each episode's largest heap before a collection, bytes (what the cycle ending there collected from).
  const ends: number[] = [];
  const heaps: number[] = [];
  for (const e of mine) {
    const end = e.ts + e.dur;
    const last = ends.length - 1;
    if (ends.length && e.ts - ends[last]! < gapUs) {
      ends[last] = Math.max(ends[last]!, end);
      heaps[last] = Math.max(heaps[last]!, e.heapBefore);
    } else {
      ends.push(end);
      heaps.push(e.heapBefore);
    }
  }
  return { pid, ends, heaps };
}

/// The least trace time a cycle-read rung is owed (ms): the chats x10 rung closes its cycles (8-30 s each) well inside it.
export const RUNG_BASE_MS = 180_000;

/// Each cycle-read rung's share of the axis's trace budget (ms): RUNG_BASE_MS each, and the rest in step with the rung's
/// count. A cycle's length grows with the count, since one focused page allocates while the shared heap, and so V8's
/// allocation limit, grows about 11 MB per chat (perf cron 2026-12-13 06:43Z, sha 0213fc20: chats x10 cycles 8-30 s,
/// x100 160-205 s). A fixed 300 s a rung gave x50 one closed cycle and x100 none, and that ladder's ratio (1.68) was a
/// floored point ratio with no interval behind it. At 10/50/100 and 1,500 s: 240, 480 and 780 s; time a rung leaves
/// unused goes to the next.
export function rungShares(rungs: number[], totalMs: number, baseMs = RUNG_BASE_MS): number[] {
  const base = Math.min(baseMs, totalMs / rungs.length);
  const rest = totalMs - base * rungs.length;
  const sum = rungs.reduce((a, b) => a + b, 0);
  return rungs.map((rung) => base + (rest * rung) / sum);
}

/// The earliest time (same clock as the ends, microseconds) at which `need` whole steady cycles can have closed, given
/// the steady major-collection ends seen so far, the trace's start and now. It is optimistic: a cycle lasts at least the
/// longest one seen, or, before two ends, at least the time since the last end (or the start); so a rung stops tracing
/// only when even this cannot fit its deadline, and never cuts off a reading that could still resolve.
export function cyclesEarliestEnd(steady: number[], startUs: number, nowUs: number, need: number): number {
  if (steady.length >= need + 1) return steady[need]!;
  const last = steady.length ? steady[steady.length - 1]! : null;
  const spans = steady.slice(1).map((t, i) => t - steady[i]!);
  const cycle = spans.length ? Math.max(...spans, nowUs - last!) : nowUs - (last ?? startUs);
  // Before the first end, the first may come now and starts no cycle of its own.
  if (last === null) return nowUs + need * cycle;
  return Math.max(nowUs, last + cycle) + (need - steady.length) * cycle;
}

/// Whether a cycle-read metric resolved at every rung: each rung closed at least `min` whole cycles, so each has a
/// jackknife error. A metric that did not is "unresolved": no ratio is scored for it, and the ladder's ratio_max is not
/// published that run, as with a metric a rung could not read. A floored ratio of rates with no error behind them (the
/// 1.68 of 2026-12-13) is a number nobody measured.
export function cyclesResolved(cycles: (number | null | undefined)[], min: number): boolean {
  return cycles.every((n) => typeof n === "number" && n >= min);
}

/// A rate from the cycles a rung did close, when it closed too few for a jackknife (low confidence): the closed cycles'
/// cost plus the open cycle after them, whose collection is still owed. Chats x100 on the fleet (2026-12-13) closed one
/// 9.7 s cycle after the forced collection, then no major collection in 480 s: the rung still holds a reading, bounded
/// on both sides:
///   low   everything seen, closed cycles and open tail, over the whole span: the open cycle's collection is not in it
///   high  the same with one more collection charged now, at the largest closed cycle's collection cost (its cost less
///         the open tail's quiet rate over its length): a later collection would spread over a longer span, so reads
///         lower, unless it costs more than any seen
/// The rate is the middle of the two, and its standard error a SIGMAS-th of half their gap, so the ratio's interval
/// (ratioInterval) spans both bounds; `noise` adds in quadrature. With one collection end and no closed cycle (chats
/// x100 on the fleet, 2026-12-13 11:30Z: 4 / 1 / 0 cycles), the collection charged is that end's own: the CPU over the
/// quiet rate in the COLLECTION_WINDOW_US before it. Null with no collection end or no open tail.
///   bounds  the major collections' end times, ascending; traceEnd the reading's last sample time (same clock)
export function cycleEstimate(bounds: number[], times: number[], values: number[], traceEnd: number, noise = 0) {
  const closed = cycleRate(bounds, times, values);
  const last = bounds[bounds.length - 1];
  if (last === undefined || traceEnd <= last) return null;
  const at = (t: number) => interpolate(times, values, t);
  const tail = at(traceEnd) - at(last);
  const tailSpan = traceEnd - last;
  const quiet = tail / tailSpan;
  const collection = closed
    ? Math.max(
        0,
        ...Array.from(
          { length: closed.cycles },
          (_, i) => at(bounds[i + 1]!) - at(bounds[i]!) - quiet * (bounds[i + 1]! - bounds[i]!),
        ),
      )
    : Math.max(0, at(last) - at(last - COLLECTION_WINDOW_US) - quiet * COLLECTION_WINDOW_US);
  const closedSpan = closed?.span ?? 0;
  const closedCost = closed ? closed.rate * closed.span : 0;
  const span = closedSpan + tailSpan;
  const low = (closedCost + tail) / span;
  const high = low + collection / span;
  return {
    rate: (low + high) / 2,
    se: Math.hypot((high - low) / 2 / SIGMAS, noise),
    low,
    high,
    cycles: closed?.cycles ?? 0,
    span,
    collection,
  };
}

/// How far before a lone collection end its cost is read (microseconds): a major collection of the chats' shared heap
/// runs 1-10 s of parallel marking and sweeping (x10 1.3 s, x100 a 9.7 s cycle of 5.9 s CPU), so 15 s holds it.
export const COLLECTION_WINDOW_US = 15_000_000;

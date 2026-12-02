// l10n-allow-file: benchmark output, not shipped UI.
// Agent Activity scrubbing (model.ts `step`, `currentEvent`, the `scrub` reducer): holding an arrow key in the
// viewer steps one event per press, and each press finds the current event by seq in the selected session's
// events. The bench times STEPS presses from the middle of a session of N events (half forward, half back) and
// reports the median of ROUNDS rounds per size, ms per press.
//   bun bench/agent-activity-scrub.bench.ts [rounds=9] [steps=200]
import {
  initialActivityState,
  reduceActivity,
  step,
  type ActivityEvent,
  type ActivityState,
} from "../src/agent-activity/model";
import { perfRow, TARGET_MS } from "./perfRow";

const ROUNDS = Number(process.argv[2] ?? 9);
const STEPS = Number(process.argv[3] ?? 200);
const SIZES = [1000, 10000, 50000];

function stateOf(size: number): ActivityState {
  const events: ActivityEvent[] = Array.from({ length: size }, (_, seq) => ({
    seq,
    time: seq * 10,
    kind: seq % 3 ? "observe" : "act",
    ok: true,
  }));
  let state = reduceActivity(initialActivityState(), { type: "events", session: "s0", events } as never);
  state = reduceActivity(state, { type: "select", id: "s0" } as never);
  return reduceActivity(state, { type: "scrub", seq: size >> 1 } as never);
}

const median = (values: number[]) => [...values].sort((a, b) => a - b)[values.length >> 1]!;
const p95 = (values: number[]) => [...values].sort((a, b) => a - b)[Math.ceil(values.length * 0.95) - 1]!;

for (const size of SIZES) {
  const start = stateOf(size);
  const perPress: number[] = [];
  for (let round = 0; round < ROUNDS; round += 1) {
    let state = start;
    const t0 = performance.now();
    for (let press = 0; press < STEPS; press += 1) state = step(state, press < STEPS / 2 ? 1 : -1);
    perPress.push((performance.now() - t0) / STEPS);
    if (state.scrubSeq !== start.scrubSeq) throw new Error(`scrub drifted: ${state.scrubSeq} vs ${start.scrubSeq}`);
  }
  const p50 = median(perPress);
  console.log(`events=${size} press p50=${p50.toFixed(4)} ms p95=${p95(perPress).toFixed(4)} ms`);
  perfRow({
    name: `agent_activity.scrub_press.${size}`,
    p50,
    p95: p95(perPress),
    unit: "ms",
    target: TARGET_MS.frameWork,
  });
}

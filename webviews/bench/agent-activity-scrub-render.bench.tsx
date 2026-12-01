// l10n-allow-file: bench fixture names, not shipped UI.
// Agent Activity's split, one scrub step rendered: the session list holds SESSIONS rows across 8 machines and
// the selected session has 400 steps. Each step dispatches a `scrub` (the arrow key in the viewer) and React
// renders it. Before SessionRow was memoized, every row took the whole state and re-rendered on each step;
// now only the detail pane does.
//   bun bench/agent-activity-scrub-render.bench.tsx [rounds=5] [steps=40]
// Prints p50 and p95 of ms per rendered step at each size.
/// <reference types="bun" />
import { act, useCallback, useState } from "react";
import { JSDOM } from "jsdom";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  localStorage: dom.window.localStorage,
  IS_REACT_ACT_ENVIRONMENT: true,
});
const { createRoot } = await import("react-dom/client");
const { groups, initialActivityState, reduceActivity } = await import("../src/agent-activity/model");
const { ActivityView } = await import("../src/agent-activity/view");
const { perfRow, TARGET_MS } = await import("./perfRow");
type ActivityState = import("../src/agent-activity/model").ActivityState;

const ROUNDS = Number(process.argv[2] ?? 5);
const STEPS = Number(process.argv[3] ?? 40);
const SIZES = [400, 2000];
const EVENTS = 400;

function stateOf(size: number): ActivityState {
  let state = initialActivityState();
  for (let m = 0; m < 8; m += 1) {
    const machine = `m${m}`;
    const sessions = Array.from({ length: size / 8 }, (_, i) => ({
      id: `${machine}-s${i}`,
      machine,
      machineName: `Machine ${m}`,
      label: `Session ${i}`,
      agentKind: "claude",
      agentName: `Agent ${i}`,
      attribution: "",
      colorHex: "#4a90e2",
      targetApps: [],
      status: "active",
      startedAt: i,
      lastActionAt: i,
    }));
    state = reduceActivity(state, { type: "sessions", machine, sessions });
  }
  const events = Array.from({ length: EVENTS }, (_, seq) => ({ seq, time: seq * 10, kind: "act", ok: true }));
  state = reduceActivity(state, { type: "events", session: "m0-s0", events });
  state = reduceActivity(state, { type: "select", id: "m0-s0" });
  return reduceActivity(state, { type: "scrub", seq: EVENTS >> 1 });
}

let dispatchOut: (action: any) => void = () => undefined;
function Harness({ initial }: { initial: ActivityState }) {
  const [state, setState] = useState(initial);
  // As main.tsx: one dispatch for the page's life.
  const dispatch = useCallback((action: any) => setState((s) => reduceActivity(s, action)), []);
  dispatchOut = dispatch;
  return (
    <ActivityView state={state} dispatch={dispatch} groups={groups(state)} loadFrame={() => new Promise(() => {})} />
  );
}

const sorted = (values: number[]) => [...values].sort((a, b) => a - b);
const median = (values: number[]) => sorted(values)[values.length >> 1]!;
const p95 = (values: number[]) => sorted(values)[Math.ceil(values.length * 0.95) - 1]!;

for (const size of SIZES) {
  const perStep: number[] = [];
  for (let round = 0; round < ROUNDS; round += 1) {
    const element = document.createElement("div");
    document.body.append(element);
    const root = createRoot(element);
    await act(async () => root.render(<Harness initial={stateOf(size)} />));
    const rows = element.querySelectorAll(".session").length;
    if (rows < size) throw new Error(`rows missing: ${rows} of ${size}`);
    for (let i = 0; i < STEPS; i += 1) {
      const seq = (EVENTS >> 1) + (i < STEPS / 2 ? i : STEPS - i);
      const t0 = performance.now();
      await act(async () => dispatchOut({ type: "scrub", seq }));
      perStep.push(performance.now() - t0);
    }
    await act(async () => root.unmount());
    element.remove();
  }
  const p50 = median(perStep);
  console.log(`sessions=${size} scrub render p50=${p50.toFixed(2)} ms p95=${p95(perStep).toFixed(2)} ms`);
  perfRow({
    name: `agent_activity.scrub_render.${size}`,
    p50,
    p95: p95(perStep),
    unit: "ms",
    target: TARGET_MS.frameWork,
  });
}
process.exit(0);

// l10n-allow-file: bench output.
// The thread rail's frame budget at 120 Hz (#84226): 240 frames (FRAMES) of a transcript fling, the
// hover and zipper waves following the pointer, and a token streamed into a 2,000-turn and a
// 1,000-turn chat with the rail's filters and offered choices read each frame. Prints per-frame
// p50/p99, the total, and how many forced-layout rect reads and list.querySelector calls ran.
// MODE=caches times only the minimap model work (no DOM). Runs under jsdom: JS time only.
//   cd webviews && bun bench/thread-rail-frame-budget.bench.ts
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { HoverWave, ZipperWave } from "../src/agent-session/acpmux/threadMinimap/hoverWave";
import { listOrigin } from "../src/agent-session/acpmux/threadMinimap/listOrigin";
import {
  filterTurns,
  minimapTurns,
  railShowsOffered,
  ROW_PITCH,
  WAVE_SHAPES,
  type MinimapTurns,
} from "../src/agent-session/acpmux/threadMinimap/model";

const cleanups: (() => void)[] = [];

function setupScrollRailDom(tickCount = 60) {
  const dom = new JSDOM(
    "<!doctype html><div class=acpmux-scroll><div class=acpmux-minimap><nav class=acpmux-minimap__rail><ol class=acpmux-minimap__list></ol></nav></div></div>",
    { url: "http://localhost/", pretendToBeVisual: true },
  );
  const win = dom.window;
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "HTMLElement",
    "Element",
    "Node",
    "Event",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "__cmuxRailWaveClock",
  ];
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

  const rafQueue: FrameRequestCallback[] = [];
  let rafId = 0;
  let fakeNow = 1000;
  const raf = (cb: FrameRequestCallback) => {
    rafQueue.push(cb);
    return ++rafId;
  };
  const caf = () => {};

  Object.assign(scope, {
    window: win,
    document: win.document,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    __cmuxRailWaveClock: () => fakeNow,
  });

  cleanups.push(() => {
    for (const [key, had, value] of saved) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
    win.close();
  });

  const scroller = win.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const rail = win.document.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
  const list = win.document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  for (let i = 0; i < tickCount; i += 1) {
    const li = win.document.createElement("li");
    li.className = "acpmux-minimap__entry";
    const btn = win.document.createElement("button");
    btn.className = "acpmux-minimap__tick";
    btn.dataset.tick = String(i);
    const bar = win.document.createElement("span");
    bar.className = "acpmux-minimap__bar";
    const dot = win.document.createElement("span");
    dot.className = "acpmux-minimap__dot";
    btn.append(bar, dot);
    li.append(btn);
    list.append(li);
  }

  return {
    win,
    scroller,
    rail,
    list,
    advanceClock(ms: number) {
      fakeNow += ms;
      return fakeNow;
    },
    flushRaf() {
      const due = rafQueue.splice(0, rafQueue.length);
      for (const cb of due) cb(fakeNow);
    },
  };
}

const FRAMES = Number(process.env.FRAMES ?? 240);
const { win, scroller, rail, list, advanceClock, flushRaf } = setupScrollRailDom(60);
let rectReads = 0;
list.getBoundingClientRect = () => {
  rectReads += 1;
  return { top: 120, left: 8, width: 32, height: 480, bottom: 600, right: 40, x: 8, y: 120, toJSON() {} } as DOMRect;
};
let qsCalls = 0;
const origQS = list.querySelector.bind(list);
list.querySelector = ((sel: string) => {
  qsCalls += 1;
  return origQS(sel);
}) as typeof list.querySelector;
const zipper = new ZipperWave(
  () => rail,
  () => list,
  () => 60,
  ROW_PITCH,
);
const hover = new HoverWave(
  Object.values(WAVE_SHAPES)[0]!,
  () => rail,
  () => list,
  () => 60,
  ROW_PITCH,
);
const TURNS = 2000;
const baseRows: AcpmuxRow[] = [];
for (let i = 0; i < TURNS; i += 1) {
  baseRows.push({
    id: `user-${i}`,
    kind: "user",
    text: `Prompt ${i}`,
    version: 1,
    at: 1_700_000_000_000 + i * 1000,
    ...(i % 7 === 3 ? { incoming: { kind: "message", message: { name: "worker-1" } } } : {}),
  } as unknown as AcpmuxRow);
  baseRows.push({
    id: `asst-${i}`,
    kind: "assistant",
    text: `Reply ${i}`,
    version: 1,
    at: 1_700_000_000_500 + i * 1000,
  } as unknown as AcpmuxRow);
}
let cur1 = baseRows.slice();
let cur2 = baseRows.slice(0, 1000);
let prev1: MinimapTurns = minimapTurns(cur1, "pane-1");
let prev2: MinimapTurns = minimapTurns(cur2, "pane-2");
listOrigin(list);
rectReads = 0;
qsCalls = 0;
filterTurns(prev1.turns, prev1.ticks, 0, "agents");
railShowsOffered(prev1.turns, prev1.ticks);
railShowsOffered(prev2.turns, prev2.ticks);
const times: number[] = [];
for (let f = 0; f < FRAMES; f += 1) {
  advanceClock(8.33);
  const t0 = performance.now();
  if (process.env.MODE !== "caches") {
    scroller.scrollTop = f * 48;
    scroller.dispatchEvent(new win.Event("scroll"));
    const y = 120 + (f % 40) * ROW_PITCH;
    listOrigin(list);
    zipper.aim(y);
    hover.aim(y);
    flushRaf();
  }
  const next1 = cur1.slice();
  const last1 = next1.length - 1;
  next1[last1] = { ...next1[last1]!, text: `Reply ${TURNS - 1} tok ${f}`, version: f + 2 } as AcpmuxRow;
  prev1 = minimapTurns(next1, "pane-1", prev1, { base: cur1, rows: next1, from: last1 });
  cur1 = next1;
  filterTurns(prev1.turns, prev1.ticks, 0, "agents");
  filterTurns(prev1.turns, prev1.ticks, 0, "mine");
  railShowsOffered(prev1.turns, prev1.ticks);
  const next2 = cur2.slice();
  const last2 = next2.length - 1;
  next2[last2] = { ...next2[last2]!, text: `Reply p2 tok ${f}`, version: f + 2 } as AcpmuxRow;
  prev2 = minimapTurns(next2, "pane-2", prev2, { base: cur2, rows: next2, from: last2 });
  cur2 = next2;
  railShowsOffered(prev2.turns, prev2.ticks);
  times.push(performance.now() - t0);
}
const total = times.reduce((a, b) => a + b, 0);
times.sort((a, b) => a - b);
const pct = (p: number) => times[Math.min(times.length - 1, Math.floor(times.length * p))]!;
console.log(
  `BENCH p50=${pct(0.5).toFixed(3)} p99=${pct(0.99).toFixed(3)} total=${total.toFixed(1)} rectReads=${rectReads} querySelector=${qsCalls}`,
);
zipper.leave();
hover.leave();
while (cleanups.length) cleanups.pop()?.();

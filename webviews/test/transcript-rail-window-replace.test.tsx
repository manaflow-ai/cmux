// Jumping from a historical rail window back to the chat tail replaces all held rows while flipping
// `canLoadNewer` from true to false (`jumpNewer` reaching the end / `returnToLatest`). VirtualTranscript
// must reset the prior window's `olderRoom`, must not arm `heldPlace` to yank scrollTop back to the old
// window's origin, and must defer `checkOlder`/`checkNewer` by one animation frame so ThreadMinimap can
// move `scrollTop` to the target prompt first (Leo: "scroll rail clicking and fast scroll need to be able
// to respond quickly").
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const frames = new Map<number, FrameRequestCallback>();
let frameId = 0;
async function paintFrame() {
  const due = [...frames.values()];
  frames.clear();
  for (const callback of due) callback(performance.now());
  await new Promise((resolve) => setTimeout(resolve, 0));
}
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: (callback: FrameRequestCallback) => {
    frames.set(++frameId, callback);
    return frameId;
  },
  cancelAnimationFrame: (id: number) => frames.delete(id),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
let drawnRows = 12_000;
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", { configurable: true, get: () => drawnRows });
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, value);
  },
});
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const height = this.dataset.rowId ? 80 : 0;
  return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: height, width: 0, height, toJSON() {} } as DOMRect;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const makeTurns = (from: number, count: number) => {
  const raw = Array.from({ length: count }, (_, i) => {
    const index = from + i;
    return [
      row(`t${index}-user`, "user", { text: `Question ${index}` }),
      row(`t${index}-answer`, "assistant", { text: `Answer ${index}.` }),
      row(`t${index}-end`, "turnSummary", { status: "completed", durationMs: 1_000 }),
    ];
  }).flat();
  return turnView(raw, new Set(), { working: false, now: at });
};

test("replacing a historical window with the chat tail defers checkOlder one frame and resets olderRoom without holding the old anchor", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  let olderAsks = 0;
  const onLoadOlder = () => {
    olderAsks += 1;
    return new Promise<void>(() => {});
  };
  const historicalRows = makeTurns(1, 8);
  const tailRows = makeTurns(1180, 20);
  try {
    // 1. Reader is at the very top of a historical window (turn 1: canLoadOlder=false, canLoadNewer=true).
    drawnRows = 2_400;
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={historicalRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder={false}
          canLoadNewer
          promptCount={1200}
          onLoadOlder={onLoadOlder}
          sessionId="s-rail-tail"
        />,
      ),
    );
    await act(async () => paintFrame());
    const scroller = dom.window.document.querySelector(".acpmux-scroll") as HTMLElement;
    expect(scroller).toBeTruthy();
    scroller.scrollTop = 120;
    expect(olderAsks).toBe(0);

    // 2. Rail jump lands at the chat's tail: disjoint rows, canLoadNewer flips true -> false, canLoadOlder=true.
    drawnRows = 40_000;
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={tailRows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder
          canLoadNewer={false}
          promptCount={1200}
          onLoadOlder={onLoadOlder}
          sessionId="s-rail-tail"
        />,
      ),
    );

    // Must NOT fire checkOlder synchronously on the stale scrollTop=120 before ThreadMinimap jumps on rAF.
    expect(olderAsks).toBe(0);

    // Older reserve must be re-seeded for the tail window (not collapsed at 0 from turn 1).
    const spacer = dom.window.document.querySelector(".acpmux-spacer") as HTMLElement;
    expect(spacer).toBeTruthy();
    const totalHeight = Number.parseFloat(spacer.style.height || "0");
    expect(totalHeight).toBeGreaterThan(10_000);

    // Simulate ThreadMinimap jumping scrollTop to the target near the bottom on the next frame, then paint.
    const jumpTarget = totalHeight - VIEWPORT;
    scroller.scrollTop = jumpTarget;
    await act(async () => paintFrame());

    // After the frame paints at the tail target, neither heldPlace nor checkOlder may yank scrollTop or page older.
    expect(scroller.scrollTop).toBeGreaterThan(jumpTarget - 500);
    expect(olderAsks).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("an overlapping rail jump with bumped windowGeneration resets exhausted olderRoom from turn 1 and defers checkOlder", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  let olderAsks = 0;
  const onLoadOlder = () => {
    olderAsks += 1;
    return new Promise<void>(() => {});
  };
  // Turns 1..20 (visited turn 1: canLoadOlder=false -> olderRoom exhausted at 0)
  const turn1Window = makeTurns(1, 20);
  // Overlapping forward jump: turns 18..38 shares turns 18..20 with turn1Window, so rowsReplaced is false!
  const overlappingTail = makeTurns(18, 21);
  try {
    drawnRows = 6_000;
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={turn1Window}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder={false}
          canLoadNewer
          windowGeneration={1}
          promptCount={1200}
          onLoadOlder={onLoadOlder}
          sessionId="s-rail-overlap"
        />,
      ),
    );
    await act(async () => paintFrame());
    const scroller = dom.window.document.querySelector(".acpmux-scroll") as HTMLElement;
    expect(scroller).toBeTruthy();
    scroller.scrollTop = 80;

    // Overlapping forward jump bumps windowGeneration 1 -> 2 and reaches the tail (canLoadNewer: true -> false).
    drawnRows = 40_000;
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={overlappingTail}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder
          canLoadNewer={false}
          windowGeneration={2}
          promptCount={1200}
          onLoadOlder={onLoadOlder}
          sessionId="s-rail-overlap"
        />,
      ),
    );

    // Must still defer checkOlder by 1 frame even though old and new windows overlap on turns 18..20.
    expect(olderAsks).toBe(0);

    // Exhausted olderRoom=0 from visiting turn 1 must be reset and re-seeded (not permanently collapsed).
    const spacer = dom.window.document.querySelector(".acpmux-spacer") as HTMLElement;
    expect(spacer).toBeTruthy();
    const totalHeight = Number.parseFloat(spacer.style.height || "0");
    expect(totalHeight).toBeGreaterThan(10_000);

    const jumpTarget = totalHeight - VIEWPORT;
    scroller.scrollTop = jumpTarget;
    await act(async () => paintFrame());
    expect(scroller.scrollTop).toBeGreaterThan(jumpTarget - 500);
    expect(olderAsks).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});

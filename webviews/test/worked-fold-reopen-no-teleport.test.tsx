// l10n-allow-file: test fixture prompts, replies and tool calls, not shipped UI.
// Reproduces Leo's 2026-12-19 recording:
//   1. Expand "Working for" / "Worked for"
//   2. Expand an inner tool call inside it
//   3. Collapse "Working for" / "Worked for" (which also forgets inner open calls)
//   4. Re-open "Working for" / "Worked for"
//
// Two bugs combined to hijack the scroll on collapse and teleport the clicked header on re-open:
// - Bug A (VirtualTranscript): the "close a little over the end -> startBottomStack" branch did not
//   check that the active fold was closing, so re-opening a shorter fold while foldRoom > rowsEnd
//   called startBottomStack -> dropFoldRoom + follow(true) and teleported the header downward.
// - Bug B (roomUnder.ts `tailHoldFor`): an explicit collapse in a running turn (`folding: true`)
//   accumulated the collapsed height into `tailHold`, leaving blank room at the bottom and defeating
//   `bottomStackFold`.
import { afterAll, beforeEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { drawShippedList } from "./support/shippedList";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const observers = new Map<HTMLElement, Set<ResizeObserverCallback>>();
const measuredHeights = new Map<string, number>();

class TestResizeObserver {
  private readonly callback: ResizeObserverCallback;
  private readonly targets = new Set<HTMLElement>();
  constructor(callback: ResizeObserverCallback) {
    this.callback = callback;
  }
  observe(target: Element) {
    const node = target as HTMLElement;
    this.targets.add(node);
    let set = observers.get(node);
    if (!set) {
      set = new Set();
      observers.set(node, set);
    }
    set.add(this.callback);
  }
  unobserve(target: Element) {
    const node = target as HTMLElement;
    this.targets.delete(node);
    observers.get(node)?.delete(this.callback);
  }
  disconnect() {
    for (const node of this.targets) observers.get(node)?.delete(this.callback);
    this.targets.clear();
  }
}

const scope = globalThis as Record<string, unknown>;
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
  ResizeObserver: TestResizeObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
// This test exercises TranscriptView's `foldRoom`, `startBottomStack`, and `tailHoldFor` paths.
const restoreList = drawShippedList(dom.window);

const { turnView, WORKED } = await import("../src/agent-session/acpmux/conversation/turns");

const VIEWPORT = 600;
const spacer = () => dom.window.document.querySelector<HTMLElement>(".acpmux-spacer");
const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
const spacerHeight = () => parseFloat(spacer()?.style.height || "0") || 0;

Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    if (this.classList?.contains("acpmux-scroll")) return Math.max(VIEWPORT, spacerHeight());
    return VIEWPORT;
  },
});

const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    const raw = offsets.get(this) ?? 0;
    if (this.classList?.contains("acpmux-scroll")) {
      const max = Math.max(0, spacerHeight() - VIEWPORT);
      return Math.max(0, Math.min(raw, max));
    }
    return raw;
  },
  set(this: HTMLElement, value: number) {
    if (this.classList?.contains("acpmux-scroll")) {
      const max = Math.max(0, spacerHeight() - VIEWPORT);
      offsets.set(this, Math.max(0, Math.min(value, max)));
    } else {
      offsets.set(this, value);
    }
  },
});

dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const row = this.closest<HTMLElement>(".acpmux-row");
  const at = row ? (Number.parseFloat(row.style.top) || 16) + (Number.parseFloat(row.style.marginTop) || 0) - 16 : 0;
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const shift = thread ? Number.parseFloat(thread.style.top) || 0 : 0;
  const top = row ? at + shift - (scroller()?.scrollTop ?? 0) : 0;
  const id = row?.dataset.rowId;
  const height = id ? (measuredHeights.get(id) ?? 0) : 0;
  return { top, bottom: top + height, left: 0, right: 0, width: 760, height, x: 0, y: top, toJSON() {} } as DOMRect;
};

type Played = {
  node: HTMLElement;
  keyframes: Keyframe[];
  options: KeyframeAnimationOptions;
  finish: () => void;
  finished: boolean;
};
let played: Played[] = [];
(dom.window.HTMLElement.prototype as unknown as { animate: unknown }).animate = function (
  this: HTMLElement,
  keyframes: Keyframe[],
  options: KeyframeAnimationOptions,
) {
  let finished = false;
  const animation = {
    currentTime: 0,
    effect: {
      getComputedTiming: () => ({ progress: 0 }),
      getTiming: () => options,
      setKeyframes(next: Keyframe[]) {
        one.keyframes = next;
      },
    },
    onfinish: null as null | (() => void),
    oncancel: null as null | (() => void),
    cancel() {},
    finish() {
      if (finished) return;
      finished = true;
      one.finished = true;
      animation.onfinish?.();
    },
  };
  const one: Played = { node: this, keyframes, options, finish: () => animation.finish(), finished: false };
  played.push(one);
  return animation;
};

const clock = performance.now.bind(performance);
let skew = 0;
performance.now = () => clock() + skew;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

beforeEach(() => {
  played = [];
  measuredHeights.clear();
  observers.clear();
  skew = 0;
  delete dom.window.document.documentElement.dataset.agentMotion;
});

afterAll(async () => {
  performance.now = clock;
  restoreList();
  await teardownDom(saved, { window: dom.window, scope });
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const call = (id: string) => ({
  kind: "tool",
  text: "",
  tool: {
    id,
    title: `Read src/${id}.ts`,
    kind: "read",
    status: "completed",
    output: Array.from({ length: 18 }, (_, i) => `line ${i + 1}: ${id}`).join("\n"),
  },
});
const finishedTurn = (index: number) => [
  row(`t${index}-user`, "user", { text: `Question ${index}` }),
  row(`t${index}-run`, "activity", { items: Array.from({ length: 6 }, (_, step) => call(`t${index}-${step}`)) }),
  row(`t${index}-answer`, "assistant", { text: `Answer ${index}.\n\nWith a second paragraph so the turn has height.` }),
  row(`t${index}-end`, "turnSummary", { status: "completed", durationMs: 12_000, toolCount: 6 }),
];
const runningTail = () => [
  row("live-user", "user", { text: "Check the running turn collapse" }),
  row("live-run", "activity", {
    items: Array.from({ length: 6 }, (_, step) => call(`live-${step}`)),
  }),
  row("live-note", "assistant", { text: "Inspecting the fold transition.", assistantPhase: "commentary" }),
];

const reportRowHeight = async (rowId: string, height: number) => {
  const node = dom.window.document.querySelector<HTMLElement>(
    `[data-row-id="${rowId}"], [data-row-id="${rowId}:fold"]`,
  );
  expect(node).toBeTruthy();
  const actualId = node!.dataset.rowId!;
  measuredHeights.set(actualId, height);
  const cbs = observers.get(node!);
  expect(cbs?.size ?? 0).toBeGreaterThan(0);
  const entry = {
    target: node!,
    borderBoxSize: [{ blockSize: height, inlineSize: 760 }],
    contentRect: { height, width: 760 },
  } as unknown as ResizeObserverEntry;
  await act(async () => {
    for (const cb of cbs!) cb([entry], {} as ResizeObserver);
  });
};

const scrollTo = async (top: number) => {
  await act(async () => {
    scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: top - scroller().scrollTop }));
    scroller().scrollTop = top;
    scroller().dispatchEvent(new dom.window.Event("scroll"));
  });
};

const finishAnimations = async () => {
  await act(async () => {
    for (const item of played.slice()) item.finish();
  });
};

function mount(rows: readonly AcpmuxRow[], working: boolean) {
  const root = createRoot(dom.window.document.getElementById("root")!);
  let expanded = new Set<string>();
  const render = () =>
    root.render(
      <VirtualTranscript
        rows={turnView(rows, expanded, { working })}
        sessionId={working ? "session-running" : "session-finished"}
        working={working}
        expanded={expanded}
        onToggleActivity={(id) => {
          const next = new Set(expanded);
          if (next.has(id)) {
            next.delete(id);
            // Matches App.tsx `forgetInsideTurn`: collapsing a turn's work forgets inner open calls.
            measuredHeights.delete("live-run");
            measuredHeights.delete("live-run:fold");
            measuredHeights.delete("t11-run");
            measuredHeights.delete("t11-run:fold");
          } else {
            next.add(id);
          }
          expanded = next;
          render();
        }}
      />,
    );
  return { root, render };
}

test("running turn at bottom: collapsing Working for with an expanded inner call leaves no phantom tailHold blank room, and re-opening keeps Working for anchored", async () => {
  const rows = [...Array.from({ length: 10 }, (_, i) => finishedTurn(i)).flat(), ...runningTail()];
  const { root, render } = mount(rows, true);
  const workingBtn = () =>
    dom.window.document.querySelector<HTMLElement>(
      `[data-row-id="${WORKED}-live-user"] button.cv-worked__toggle, [data-row-id="${WORKED}-live-user"] button.cv-worked`,
    )!;
  try {
    await act(async () => render());
    const collapsedHeight = spacerHeight();
    expect(workingBtn()).toBeTruthy();

    // 1. Expand Working for
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("true");
    const expandedHeight = spacerHeight();
    expect(expandedHeight).toBeGreaterThan(collapsedHeight);

    // 2. Expand an inner tool call (+400px) and scroll to bottom
    await reportRowHeight("live-run", 520);
    const withInnerHeight = spacerHeight();
    expect(withInnerHeight).toBeGreaterThan(expandedHeight + 200);
    await scrollTo(Math.max(0, spacerHeight() - VIEWPORT));
    await act(async () => render());

    // 3. Collapse Working for at the bottom -> must NOT accumulate ~500px into tailHold blank room
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("false");
    expect(spacerHeight()).toBeLessThanOrEqual(collapsedHeight + 4);
    await finishAnimations();

    // 4. Re-open Working for (now shorter without the inner tool call) -> must stay at clicked pixel
    const beforeReopenTop = workingBtn().getBoundingClientRect().top;
    const beforeReopenScroll = scroller().scrollTop;
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("true");
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(beforeReopenTop, 0);
    expect(scroller().scrollTop).toBeCloseTo(beforeReopenScroll, 0);

    // After the fold hold settles, Working for must still not teleport
    skew += 10_000;
    await act(async () => render());
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(beforeReopenTop, 0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("running turn slightly above bottom: expand -> inner expand -> collapse -> re-open keeps Working for anchored without teleport", async () => {
  const rows = [...Array.from({ length: 10 }, (_, i) => finishedTurn(i)).flat(), ...runningTail()];
  const { root, render } = mount(rows, true);
  const workingBtn = () =>
    dom.window.document.querySelector<HTMLElement>(
      `[data-row-id="${WORKED}-live-user"] button.cv-worked__toggle, [data-row-id="${WORKED}-live-user"] button.cv-worked`,
    )!;
  try {
    await act(async () => render());
    const collapsedHeight = spacerHeight();

    // 1. Expand Working for
    await act(async () => workingBtn().click());
    // 2. Expand inner tool call (+400px) and position slightly above bottom (60px above end)
    await reportRowHeight("live-run", 520);
    await scrollTo(Math.max(0, spacerHeight() - VIEWPORT - 60));
    await act(async () => render());

    // 3. Collapse Working for slightly above bottom
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("false");
    await finishAnimations();
    expect(spacerHeight()).toBeLessThanOrEqual(collapsedHeight + 4);

    // 4. Re-open Working for -> must stay at clicked pixel
    const beforeReopenTop = workingBtn().getBoundingClientRect().top;
    const beforeReopenScroll = scroller().scrollTop;
    await act(async () => workingBtn().click());
    expect(workingBtn().getAttribute("aria-expanded")).toBe("true");
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(beforeReopenTop, 0);
    expect(scroller().scrollTop).toBeCloseTo(beforeReopenScroll, 0);

    skew += 10_000;
    await act(async () => render());
    expect(workingBtn().getBoundingClientRect().top).toBeCloseTo(beforeReopenTop, 0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("finished turn: re-opening a shorter Worked for while foldRoom still exceeds rowsEnd never triggers bottomStackFold or teleports the header", async () => {
  const rows = Array.from({ length: 12 }, (_, i) => finishedTurn(i)).flat();
  const { root, render } = mount(rows, false);
  const workedBtn = (index: number) =>
    dom.window.document.querySelector<HTMLElement>(`[data-row-id="${WORKED}-t${index}-user"] button.cv-worked`)!;
  try {
    await act(async () => render());

    // 1. Expand last turn's Worked for and inner tool call (+420px)
    await act(async () => workedBtn(11).click());
    await reportRowHeight("t11-run", 540);
    const tallHeight = spacerHeight();

    // Scroll so Worked for sits near the top of the viewport, leaving a small amount below viewEnd
    await scrollTo(Math.max(0, tallHeight - VIEWPORT - 120));
    await act(async () => render());

    // 2. Collapse Worked for (forgets inner open call)
    await act(async () => workedBtn(11).click());
    expect(workedBtn(11).getAttribute("aria-expanded")).toBe("false");
    await finishAnimations();

    // 3. Also test direct re-open when foldRoom > rowsEnd:
    // Expand turn 11 and inner call, scroll up so collapsing turn 10 leaves foldRoom intact,
    // OR open turn 11 shorter while turn 11 is closed and older foldRoom is still above rowsEnd.
    // First confirm normal 4-step re-open stays pinned:
    const top1 = workedBtn(11).getBoundingClientRect().top;
    const scroll1 = scroller().scrollTop;
    await act(async () => workedBtn(11).click());
    expect(workedBtn(11).getAttribute("aria-expanded")).toBe("true");
    expect(workedBtn(11).getBoundingClientRect().top).toBeCloseTo(top1, 0);
    expect(scroller().scrollTop).toBeCloseTo(scroll1, 0);

    // Now test the exact Bug A geometry: keep foldRoom > rowsEnd (from closing a taller inner call
    // before foldRoom is dropped, then re-opening a shorter Worked for without scrolling away).
    // Expand inner call on t11-run (+420px), then click t11 Worked for while scrolled slightly up
    // so foldRoom is recorded at scrollTop + VIEWPORT, then immediately re-open Worked for during
    // the hold before bottom-stack finishes: opening MUST NOT invoke startBottomStack / teleport.
    await reportRowHeight("t11-run", 540);
    await scrollTo(Math.max(0, spacerHeight() - VIEWPORT - 80));
    await act(async () => render());
    await act(async () => workedBtn(11).click());
    expect(workedBtn(11).getAttribute("aria-expanded")).toBe("false");
    // Re-open right away (still shorter than before because inner call was forgotten):
    const top2 = workedBtn(11).getBoundingClientRect().top;
    const scroll2 = scroller().scrollTop;
    await act(async () => workedBtn(11).click());
    expect(workedBtn(11).getAttribute("aria-expanded")).toBe("true");
    expect(workedBtn(11).getBoundingClientRect().top).toBeCloseTo(top2, 0);
    expect(scroller().scrollTop).toBeCloseTo(scroll2, 0);
    expect(
      dom.window.document.querySelector(`[data-row-id="${WORKED}-t11-user"]`)?.hasAttribute("data-bottom-stack-fold"),
    ).toBe(false);
  } finally {
    await act(async () => root.unmount());
  }
});

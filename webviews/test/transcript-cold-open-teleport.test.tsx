// l10n-allow-file: fixture transcript text, never shipped UI.
// Regression tests for cold-open trajectory scroll teleports and chat-open layout shifts:
// 1. Backfill / loadOlder shrinking `olderRoom` (both partial and final `canLoadOlder=false`) while
//    the reader is scrolled near the bottom must keep the anchored row rock-steady (never double-subtract
//    `deltaOlder` from a browser-clamped `scrollTop` and teleport upward).
// 2. Short folded first page (`< 3 * viewH`) with `canLoadOlder=true` must not falsely trigger
//    `givesRoom` on Commit 1 while `el.scrollTop === 0`.
// 3. `openAt` targeting a row not in the initial page restores cleanly once backfill lands (and yields
//    immediately if the reader interacts first).
// 4. A browser bottom-clamp scroll echo on layout shrink never falsely drops `following`.
// 5. `heightLook` serializes `ChatDisplay` layout fields instead of `"[object Object]"` and
//    `useHeightsSettledFor` resets cleanly across adopted sessions.
import { afterAll, afterEach, expect, spyOn, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
let viewportHeight = 600;
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
  configurable: true,
  get: () => viewportHeight,
});
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    const spacer = this.querySelector?.<HTMLElement>(":scope > .acpmux-spacer");
    const height = spacer ? parseFloat(spacer.style.height) : NaN;
    return Number.isFinite(height) ? Math.round(height) : viewportHeight;
  },
});
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    const raw = offsets.get(this) ?? 0;
    const max = Math.max(0, this.scrollHeight - viewportHeight);
    // Simulate Chromium/WebKit clamping `scrollTop` immediately when `.acpmux-spacer` shrinks.
    return Math.min(raw, max);
  },
  set(this: HTMLElement, value: number) {
    const max = Math.max(0, this.scrollHeight - viewportHeight);
    offsets.set(this, Math.max(0, Math.min(Math.floor(value), max)));
  },
});

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  CustomEvent: dom.window.CustomEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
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
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { useRef } = await import("react");
const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { heightLook } = await import("../src/agent-session/acpmux/list/listEstimate");
const { ReservePlanner } = await import("../src/agent-session/acpmux/list/reservePlanner");
const { useListDock } = await import("../src/agent-session/acpmux/list/useListView");
const { useHeightsSettledFor, useUnsettledHeight } =
  await import("../src/agent-session/acpmux/conversation/unsettledHeights");

afterEach(() => {
  viewportHeight = 600;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turnsRange = (from: number, to: number) =>
  Array.from({ length: to - from + 1 }, (_, i) => {
    const n = from + i;
    return [
      row(`user-${n}`, "user", `Question ${n} about the trajectory`),
      row(
        `a-${n}`,
        "assistant",
        `Answer ${n} paragraph one with enough words to give realistic turn height.\n\nAnswer ${n} paragraph two.`,
      ),
      { ...row(`end-${n}`, "turnSummary"), status: "completed", durationMs: 1_000 },
    ];
  }).flat();

const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));

test("backfill and final loadOlder shrinking olderRoom while scrolled near bottom never teleport upward", async () => {
  const sessionId = "cold-teleport-older-shrink";
  const tailRows = turnView(turnsRange(41, 50), new Set());
  const midRows = turnView(turnsRange(26, 50), new Set());
  const fullRows = turnView(turnsRange(1, 50), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const rowScreenY = (rowId: string): number | undefined => {
    const node = dom.window.document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${rowId}"]`);
    if (!node) return undefined;
    const top = parseFloat(node.style.top);
    return Number.isFinite(top) ? top - scroller().scrollTop : undefined;
  };
  try {
    // 1. Cold open: 10 newest turns held, 40 older turns unloaded (`promptCount=50`).
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={tailRows}
          canLoadOlder
          promptCount={50}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    const initialHeight = scroller().scrollHeight;
    const initialMaxTop = initialHeight - viewportHeight;
    // Older reserve room was applied synchronously on open (much taller than just 10 turns).
    expect(initialHeight).toBeGreaterThan(6000);
    expect(scroller().scrollTop).toBe(initialMaxTop);

    // 2. Reader scrolls up 200 px from the bottom (inside the tail, well within `deltaOlder`).
    const targetScroll = initialMaxTop - 200;
    await act(async () => {
      scroller().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -200, bubbles: true }));
      scroller().scrollTop = targetScroll;
      scroller().dispatchEvent(new dom.window.Event("scroll"));
    });
    await nextFrame();
    const anchorRowId = "user-49";
    const screenYBefore = rowScreenY(anchorRowId);
    expect(screenYBefore).toBeDefined();
    const distFromBottomBefore = scroller().scrollHeight - viewportHeight - scroller().scrollTop;
    expect(distFromBottomBefore).toBeGreaterThanOrEqual(190);
    expect(distFromBottomBefore).toBeLessThanOrEqual(210);

    // 3. Backfill prepends 15 older turns while `canLoadOlder` stays true (partial reserve payoff).
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={midRows}
          canLoadOlder
          promptCount={50}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    const distFromBottomMid = scroller().scrollHeight - viewportHeight - scroller().scrollTop;
    expect(Math.abs(distFromBottomMid - distFromBottomBefore)).toBeLessThanOrEqual(24);
    const screenYMid = rowScreenY(anchorRowId);
    expect(screenYMid).toBeDefined();
    expect(Math.abs(screenYMid! - screenYBefore!)).toBeLessThanOrEqual(24);

    // 4. Final loadOlder prepends the rest and flips `canLoadOlder` to false (olderRoom drops to 0).
    // Before the fix, Chromium clamped `scrollTop` when `.acpmux-spacer` shrank and Commit B subtracted
    // `deltaOlder` a second time, teleporting thousands of px upward (often to scrollTop = 0).
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={fullRows}
          canLoadOlder={false}
          promptCount={50}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    const distFromBottomFinal = scroller().scrollHeight - viewportHeight - scroller().scrollTop;
    expect(Math.abs(distFromBottomFinal - distFromBottomBefore)).toBeLessThanOrEqual(24);
    const screenYFinal = rowScreenY(anchorRowId);
    expect(screenYFinal).toBeDefined();
    expect(Math.abs(screenYFinal! - screenYBefore!)).toBeLessThanOrEqual(24);
  } finally {
    await act(async () => root.unmount());
  }
});

test("medium folded first page (2 to 3 viewports) with canLoadOlder does not falsely give up olderRoom on cold open", async () => {
  const sessionId = "cold-medium-tail-keeps-room";
  // 8 turns (~1500px, inside [2 * 600px, 3 * 600px)): before the fix, Commit 1 passed unpositioned
  // `el.scrollTop === 0` so `under = 0 < viewH` falsely triggered `givesRoom` and wiped `olderRoom`.
  const mediumTail = turnView(turnsRange(43, 50), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={mediumTail}
          canLoadOlder
          promptCount={50}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    expect(scroller().scrollHeight).toBeGreaterThan(4000);
    expect(scroller().scrollTop).toBe(scroller().scrollHeight - viewportHeight);
  } finally {
    await act(async () => root.unmount());
  }
});

test("layout shrink bottom-clamp scroll echo stays followed while reader scroll-up disengages", async () => {
  let clock: ReturnType<typeof spyOn> | undefined;
  const sessionId = "cold-bottom-clamp-follows";
  const rowsLong = turnView(turnsRange(1, 15), new Set());
  let following = true;
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={rowsLong}
          onFollowingChange={(next) => {
            following = next;
          }}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    await nextFrame();
    expect(following).toBe(true);
    // Move the clock the list reads past OWN_WRITE_MS (240ms) so `matchedOwnWrite` is false, then shrink
    // the spacer directly (simulating native layout bottom-clamp without a programmatic write) and fire
    // `scroll`. The window is the behavior under test, so the clock moves; the test does not sleep.
    const realNow = performance.now.bind(performance);
    clock = spyOn(performance, "now").mockImplementation(() => realNow() + 260);
    const el = scroller();
    const spacer = el.querySelector<HTMLElement>(":scope > .acpmux-spacer")!;
    const prevHeight = parseFloat(spacer.style.height);
    spacer.style.height = `${prevHeight - 120}px`;
    await act(async () => {
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    await nextFrame();
    expect(following).toBe(true);

    // A genuine reader scroll-up away from bottom disengages following immediately.
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      offsets.set(el, Math.max(0, el.scrollTop - 220));
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    await nextFrame();
    expect(following).toBe(false);
  } finally {
    clock?.mockRestore();
    await act(async () => root.unmount());
  }
});

test("openAt restores once backfill brings its row, and yields if the reader scrolls first", async () => {
  const sessionId = "cold-openat-backfill";
  const tailRows = turnView(turnsRange(21, 30), new Set());
  const fullRows = turnView(turnsRange(1, 30), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={tailRows}
          canLoadOlder
          promptCount={30}
          openAt={{ rowId: "user-5", offset: 0 }}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    // Backfill loads `user-5` before any reader input: transcript jumps cleanly to `user-5`.
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={fullRows}
          canLoadOlder={false}
          promptCount={30}
          openAt={{ rowId: "user-5", offset: 0 }}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    const user5 = dom.window.document.querySelector<HTMLElement>('.acpmux-row[data-row-id="user-5"]');
    expect(user5).not.toBeNull();
    expect(scroller().scrollTop).toBeLessThan(scroller().scrollHeight - viewportHeight - 500);

    // Reader-scrolls-first branch on a new session: reader wheels up before backfill lands, so
    // `openAt` yields and does NOT yank the viewport to `user-5`.
    const sessionYield = "cold-openat-yields";
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionYield}
          rows={tailRows}
          canLoadOlder
          promptCount={30}
          openAt={{ rowId: "user-5", offset: 0 }}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    const el = scroller();
    const readerTop = Math.max(0, el.scrollTop - 160);
    await act(async () => {
      el.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      offsets.set(el, readerTop);
      el.dispatchEvent(new dom.window.Event("scroll"));
    });
    await nextFrame();
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionYield}
          rows={fullRows}
          canLoadOlder={false}
          promptCount={30}
          openAt={{ rowId: "user-5", offset: 0 }}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    expect(dom.window.document.querySelector('.acpmux-row[data-row-id="user-5"]')).toBeNull();
  } finally {
    await act(async () => root.unmount());
  }
});

test("heightLook serializes ResolvedTranscriptLook deterministically and useHeightsSettledFor resets per session", async () => {
  const baseLook = {
    font: "system",
    uiFont: "system",
    uiFamily: null,
    proseFamily: null,
    fontSize: 14,
    lineHeight: 1.5,
    codeFamily: null,
    codeScale: null,
    minimal: false,
    replyFont: null,
    replyFontSize: null,
    promptFont: null,
    promptFontSize: null,
    transcriptLook: { look: "cmux", tokens: { "row-gap": 12, density: "compact" } },
  };
  const keyDefault = heightLook({ look: baseLook, attachments: "inline" });
  const keySameReorderedTokens = heightLook({
    look: { ...baseLook, transcriptLook: { look: "cmux", tokens: { density: "compact", "row-gap": 12 } } },
    attachments: "inline",
  });
  const keyDiffToken = heightLook({
    look: { ...baseLook, transcriptLook: { look: "cmux", tokens: { density: "relaxed", "row-gap": 12 } } },
    attachments: "inline",
  });
  const keyLarger = heightLook({ look: { ...baseLook, fontSize: 18 }, attachments: "inline" });
  const keySerif = heightLook({ look: { ...baseLook, font: "serif" }, attachments: "inline" });
  const circular: Record<string, unknown> = {};
  circular.self = circular;
  expect(() => heightLook({ look: { ...baseLook, transcriptLook: circular }, attachments: "inline" })).not.toThrow();
  expect(keyDefault).not.toContain("[object Object]");
  expect(keySameReorderedTokens).toBe(keyDefault);
  expect(keyDiffToken).not.toBe(keyDefault);
  expect(keyLarger).not.toBe(keyDefault);
  expect(keySerif).not.toBe(keyDefault);

  // Verify `useHeightsSettledFor` resets its latch when adopting a new session with unsettled parts.
  const root = createRoot(dom.window.document.getElementById("root")!);
  let settledFn: (() => boolean) | undefined;
  function Probe({ resetKey, pending }: { resetKey?: string; pending: boolean }) {
    useUnsettledHeight(pending);
    settledFn = useHeightsSettledFor(true, resetKey);
    return null;
  }
  try {
    await act(async () => root.render(<Probe resetKey="newtab" pending={false} />));
    expect(settledFn?.()).toBe(true);
    await act(async () => root.render(<Probe resetKey="adopted-session" pending={true} />));
    expect(settledFn?.()).toBe(false);
    await act(async () => root.render(<Probe resetKey="adopted-session" pending={false} />));
    expect(settledFn?.()).toBe(true);
  } finally {
    await act(async () => root.unmount());
  }
});

test("hidden zero-height mount with empty rows clears data-pending-scroll once visible and rows arrive", async () => {
  const sessionId = "hidden-empty-mount";
  const rows = turnView(turnsRange(1, 6), new Set());
  const root = createRoot(dom.window.document.getElementById("root")!);
  const scroller = () => dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const visDesc = Object.getOwnPropertyDescriptor(dom.window.document, "visibilityState");
  let vis = "hidden";
  Object.defineProperty(dom.window.document, "visibilityState", { configurable: true, get: () => vis });
  try {
    // Mount hidden at 0px height with empty rows (spare prewarmed view), matching previous `lastBox` (600px) once shown.
    viewportHeight = 0;
    await act(async () =>
      root.render(
        <VirtualTranscript streams sessionId={sessionId} rows={[]} onToggleActivity={() => {}} expanded={new Set()} />,
      ),
    );
    await nextFrame();
    // Become visible at 600px while rows are still empty.
    viewportHeight = 600;
    vis = "visible";
    await act(async () => {
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    });
    await nextFrame();
    // Rows now arrive: `boxMeasured` must unblock initial positioning and clear `data-pending-scroll`.
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={sessionId}
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    await nextFrame();
    expect(scroller().hasAttribute("data-pending-scroll")).toBe(false);
    expect(scroller().scrollTop).toBeGreaterThan(0);
  } finally {
    if (visDesc) Object.defineProperty(dom.window.document, "visibilityState", visDesc);
    else delete (dom.window.document as unknown as Record<string, unknown>).visibilityState;
    await act(async () => root.unmount());
  }
});

test("useListDock resolves DOM dock on null Commit 1 while honoring explicit undefined opt-out", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  let latestDock: { space: number; height: number } | undefined;
  function DockProbe({ dock }: { dock: HTMLElement | null | undefined }) {
    const viewRef = useRef<HTMLDivElement>(null);
    latestDock = useListDock(dock, viewRef, undefined, undefined);
    return (
      <div className="acpmux-main">
        <div
          className="acpmux-scroll"
          ref={(node) => {
            (viewRef as { current: HTMLDivElement | null }).current = node;
            if (node) {
              node.getBoundingClientRect = () =>
                ({
                  top: 0,
                  bottom: 600,
                  height: 600,
                  left: 0,
                  right: 760,
                  width: 760,
                  x: 0,
                  y: 0,
                  toJSON() {},
                }) as DOMRect;
            }
          }}
        />
        <div
          className="acpmux-dock"
          ref={(node) => {
            if (node) {
              node.getBoundingClientRect = () =>
                ({
                  top: 480,
                  bottom: 600,
                  height: 120,
                  left: 0,
                  right: 760,
                  width: 760,
                  x: 0,
                  y: 480,
                  toJSON() {},
                }) as DOMRect;
            }
          }}
        />
      </div>
    );
  }
  try {
    await act(async () => root.render(<DockProbe dock={null} />));
    expect(latestDock?.height).toBe(120);
    expect(latestDock?.space).toBe(120);
    await act(async () => root.render(<DockProbe dock={undefined} />));
    expect(latestDock?.height).toBe(0);
    expect(latestDock?.space).toBe(0);
  } finally {
    await act(async () => root.unmount());
  }
});

test("ReservePlanner signals re-plan on dragging toggle and short-tail givesRoom transition", () => {
  const planner = new ReservePlanner();
  const rows = turnView(turnsRange(12, 15), new Set());
  const heights = new Float64Array(rows.length).fill(80);
  const gaps = new Float64Array(rows.length + 1).fill(8);
  const totalHeight = rows.length * 88;
  const plan1 = planner.plan({
    sessionId: "s-reserve",
    rows,
    firstGap: 8,
    estimateHeights: heights,
    estimateGaps: gaps,
    estimateTotalHeight: totalHeight,
    contentStart: 0,
    baseBottomPadding: 120,
    footRoom: 0,
    boxHeight: 600,
    rowWidth: 700,
    loadsOlder: true,
    canLoadNewer: false,
    earlierCount: 10,
    promptCount: 16,
    openAt: null,
    pendingScroll: true,
    tick: 0,
    rowIndexOf: (list, id) => {
      const idx = list.findIndex((r) => r.id === id);
      return idx >= 0 ? idx : undefined;
    },
  });
  expect(plan1.older).toBeGreaterThan(0);
  planner.commit(plan1, [], rows, heights, gaps, 700);
  expect(planner.setDragging(true)).toBe(true);
  expect(planner.setDragging(false)).toBe(true);
  // Short tail (`bareContent < 3 * 600`): entering `under < 600` signals re-plan and drops olderRoom to 0.
  expect(planner.noteUnder(200)).toBe(true);
  const plan2 = planner.plan({
    sessionId: "s-reserve",
    rows,
    firstGap: 8,
    estimateHeights: heights,
    estimateGaps: gaps,
    estimateTotalHeight: totalHeight,
    contentStart: 0,
    baseBottomPadding: 120,
    footRoom: 0,
    boxHeight: 600,
    rowWidth: 700,
    loadsOlder: true,
    canLoadNewer: false,
    earlierCount: 10,
    promptCount: 16,
    openAt: null,
    pendingScroll: false,
    tick: 1,
    rowIndexOf: (list, id) => {
      const idx = list.findIndex((r) => r.id === id);
      return idx >= 0 ? idx : undefined;
    },
  });
  expect(plan2.older).toBe(0);
});

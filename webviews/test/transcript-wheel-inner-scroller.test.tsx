// l10n-allow-file: test fixture rows, not shipped UI.
// Wheeling inside a scrollable tool output or code block must not detach transcript follow or force
// synchronous scrollHeight reads on the outer transcript scroller, and stray sub-threshold upward
// wheel ticks spread past UP_SCROLL_GESTURE_MS must not accumulate to break follow.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { installTranscriptScrollHeight } = await importWithDom(() => import("./support/transcriptScrollHeight"));

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  Event: dom.window.Event,
  WheelEvent: dom.window.WheelEvent,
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
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 600 });
installTranscriptScrollHeight(dom.window);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("wheeling up inside a scrollable inner box keeps transcript follow active until its top passes through", async () => {
  let innerScrollTop = 120;
  const BoxRow = ({ row }: { row: AcpmuxRow }) => (
    <div>
      {row.id === "r-box" ? (
        <div
          id="inner-scroll-box"
          style={{ overflowY: "auto", height: "100px" }}
          ref={(el) => {
            if (!el) return;
            Object.defineProperties(el, {
              scrollHeight: { configurable: true, get: () => 400 },
              clientHeight: { configurable: true, get: () => 100 },
              scrollTop: { configurable: true, get: () => innerScrollTop, set: (v: number) => (innerScrollTop = v) },
            });
          }}
        >
          <span id="inner-scroll-leaf">command output line</span>
        </div>
      ) : (
        row.text
      )}
    </div>
  );
  const registry = { user: BoxRow, assistant: BoxRow } as never;
  const rows: AcpmuxRow[] = Array.from({ length: 12 }, (_, i) => ({
    id: i === 11 ? "r-box" : `r-${i}`,
    kind: i % 2 === 0 ? "user" : "assistant",
    text: `Message ${i}`,
    version: 1,
    at: i + 1,
  }));

  const followingChanges: boolean[] = [];
  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          registry={registry}
          sessionId="session-wheel-inner"
          working
          onFollowingChange={(f) => followingChanges.push(f)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    followingChanges.length = 0;

    const leaf = dom.window.document.getElementById("inner-scroll-leaf")!;
    const box = dom.window.document.getElementById("inner-scroll-box")!;
    expect(leaf).toBeTruthy();

    // Inner box has scrollTop = 120 (> 0): wheeling up scrolls the inner box, NOT the transcript.
    await act(async () => {
      leaf.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, bubbles: true, composed: true }));
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    expect(followingChanges).toEqual([]);

    // At top with overscroll-behavior-y: contain: still keeps the wheel inside the inner box.
    innerScrollTop = 0;
    box.style.overscrollBehaviorY = "contain";
    await act(async () => {
      leaf.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, bubbles: true, composed: true }));
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    expect(followingChanges).toEqual([]);

    // At top with default overscroll: passes through to the transcript and releases follow.
    box.style.overscrollBehaviorY = "auto";
    await act(async () => {
      leaf.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, bubbles: true, composed: true }));
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    expect(followingChanges).toEqual([false]);
  } finally {
    await act(async () => root.unmount());
  }
});

test("stray upward wheel brushes separated by >250ms do not accumulate to break follow, and idle wheel ticks avoid forced scrollHeight reads", async () => {
  const SimpleRow = ({ row }: { row: AcpmuxRow }) => <div>{row.text}</div>;
  const registry = { user: SimpleRow, assistant: SimpleRow } as never;
  const rows: AcpmuxRow[] = Array.from({ length: 12 }, (_, i) => ({
    id: `m-${i}`,
    kind: i % 2 === 0 ? "user" : "assistant",
    text: `Message ${i}`,
    version: 1,
    at: i + 1,
  }));

  const followingChanges: boolean[] = [];
  const root = createRoot(dom.window.document.getElementById("root")!);
  const origPerfNow = performance.now.bind(performance);
  let fakeNow = 10_000;
  performance.now = () => fakeNow;

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          registry={registry}
          sessionId="session-wheel-gesture"
          working
          onFollowingChange={(f) => followingChanges.push(f)}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    followingChanges.length = 0;

    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    expect(scroller).toBeTruthy();

    let scrollHeightReads = 0;
    const protoDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight")!;
    Object.defineProperty(scroller, "scrollHeight", {
      configurable: true,
      get() {
        scrollHeightReads += 1;
        return protoDesc.get!.call(this);
      },
    });

    // First tiny 2px upward brush (under WHEEL_BREAK_PX = 4).
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -2, bubbles: true, composed: true }));
    });
    expect(followingChanges).toEqual([]);

    // 400ms later (> UP_SCROLL_GESTURE_MS = 250ms), another tiny 2px upward brush must NOT add to the stale one.
    fakeNow += 400;
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -2, bubbles: true, composed: true }));
    });
    expect(followingChanges).toEqual([]);

    // Downward wheel while already following with !canLoadNewer must not force scrollHeight reads.
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 20, bubbles: true, composed: true }));
    });
    expect(scrollHeightReads).toBe(0);
  } finally {
    performance.now = origPerfNow;
    await act(async () => root.unmount());
  }
});

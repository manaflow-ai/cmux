// Deterministic 120Hz fast-fling commit compression & zero-blank-frame verification for
// `useChatVirtualizer` (Round 2C).
// Pins:
// 1. A 240-tick 120Hz fling across 500 rows compresses React commits by >= 60% using the already
//    mounted overscan buffer while maintaining 100% viewport coverage (0 blank frames) on every tick.
// 2. Large single-tick jumps and bottom end-zone transitions update synchronously on the same tick.
// 3. Settling (`syncOffset` / scroll-end debounce) lands on the exact offset.
import { afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, useRef, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { ChatVirtualizerHandle } from "../src/ui/useChatVirtualizer";
import { importWithDom } from "./support/importWithDom";

// Loaded with a document in place (test/import-order-lint.test.ts): this file installs its own DOM per test.
const { useChatVirtualizer } = await importWithDom(() => import("../src/ui/useChatVirtualizer"));
const { writeScrollTop } = await importWithDom(
  () => import("../src/agent-session/acpmux/conversation/scrollController"),
);

setDefaultTimeout(30_000);

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;

let saved: readonly (readonly [string, boolean, unknown])[] | undefined;
let dom: JSDOM | undefined;
let root: Root | undefined;

function mountDom() {
  saved = KEYS.map((key) => [key, key in scope, scope[key]] as const);
  dom = new JSDOM(`<!doctype html><body><div id="root"></div></body>`, {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Node: win.Node,
    Event: win.Event,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
  });
  return { win, doc: win.document };
}

afterEach(async () => {
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  if (saved) {
    await teardownDom(saved, { scope });
    saved = undefined;
  }
  dom?.window.close();
  dom = undefined;
});

function percentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]!;
}

const ROW_COUNT = 500;
const VIEWPORT_HEIGHT = 720;
const OVERSCAN = 6;

const rowHeight = (index: number) => 48 + (index % 5) * 18;

type Probe = {
  handle: ChatVirtualizerHandle;
  scroller: HTMLDivElement | null;
  getCommits: () => number;
  resetCommits: () => void;
};

function FlingHarness({
  probe,
  count = ROW_COUNT,
  tailVersion = 0,
}: {
  probe: Ref<Probe>;
  count?: number;
  tailVersion?: number;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const commits = useRef(0);
  commits.current += 1;

  const handle = useChatVirtualizer({
    count,
    getScrollElement: () => scroller.current,
    estimateSize: rowHeight,
    getItemKey: (index) => `row-${index}`,
    measureElement: (element) => rowHeight(Number(element.getAttribute("data-index") ?? 0)),
    followOnAppend: true,
    scrollEndThreshold: 64,
    overscan: OVERSCAN,
    paddingStart: 0,
    paddingEnd: 0,
    initialRect: { width: 800, height: VIEWPORT_HEIGHT },
  });

  useImperativeHandle(probe, () => ({
    handle,
    scroller: scroller.current,
    getCommits: () => commits.current,
    resetCommits: () => {
      commits.current = 0;
    },
  }));

  return (
    <div ref={scroller} style={{ height: VIEWPORT_HEIGHT, overflow: "auto" }} data-tail={tailVersion}>
      <div style={{ height: handle.totalSize, position: "relative" }}>
        {handle.virtualItems.map((item) => (
          <div
            key={item.key}
            data-index={item.index}
            style={{ position: "absolute", top: 0, transform: `translateY(${item.start}px)`, height: item.size }}
          >
            row-{item.index}
          </div>
        ))}
      </div>
    </div>
  );
}

test("useChatVirtualizer: 240-tick 120Hz fling compresses commits by >= 60% with zero blank frames", () => {
  const { win, doc } = mountDom();
  const probe: { current: Probe | null } = { current: null };
  root = createRoot(doc.getElementById("root")!);
  act(() => root!.render(<FlingHarness probe={probe} />));

  const scroller = probe.current!.scroller!;
  const totalSize = probe.current!.handle.totalSize;
  Object.defineProperty(scroller, "clientHeight", { configurable: true, value: VIEWPORT_HEIGHT });
  Object.defineProperty(scroller, "scrollHeight", { configurable: true, value: totalSize });

  // Start near the bottom (typical chat position), then fling smoothly upward 240 ticks at 60px/tick.
  const startOffset = Math.max(0, totalSize - VIEWPORT_HEIGHT - 200);
  act(() => {
    scroller.scrollTop = startOffset;
    probe.current!.handle.api.syncOffset(startOffset);
  });
  probe.current!.resetCommits();

  const tickTimes: number[] = [];
  let blankFrames = 0;
  let offset = startOffset;

  for (let tick = 0; tick < 240; tick += 1) {
    offset = Math.max(0, offset - 60);
    const t0 = performance.now();
    act(() => {
      scroller.scrollTop = offset;
      scroller.dispatchEvent(new win.Event("scroll"));
    });
    tickTimes.push(performance.now() - t0);

    // Verify 100% viewport coverage on EVERY single tick (0 blank frames).
    const items = probe.current!.handle.virtualItems;
    const mountedStart = items[0]!.start;
    const mountedEnd = items[items.length - 1]!.end;
    const viewportEnd = Math.min(totalSize, offset + VIEWPORT_HEIGHT);
    if (mountedStart > offset || mountedEnd < viewportEnd) {
      blankFrames += 1;
    }
  }

  const commits = probe.current!.getCommits();
  tickTimes.sort((a, b) => a - b);
  const totalMs = tickTimes.reduce((sum, v) => sum + v, 0);
  console.log(
    `[bench:2C-fling] 240 scroll ticks (14,400px) -> commits=${commits} blankFrames=${blankFrames} total=${totalMs.toFixed(2)}ms p50=${percentile(tickTimes, 50).toFixed(3)}ms p95=${percentile(tickTimes, 95).toFixed(3)}ms p99=${percentile(tickTimes, 99).toFixed(3)}ms`,
  );

  expect(blankFrames).toBe(0);
  // Before coalescing: ~240 commits (1 per 60px row crossing). Target: <= 85 commits (>= 65% compression).
  expect(commits).toBeLessThanOrEqual(85);
});

test("useChatVirtualizer: large single-tick jump and bottom end-zone transitions update synchronously", () => {
  const { win, doc } = mountDom();
  const probe: { current: Probe | null } = { current: null };
  root = createRoot(doc.getElementById("root")!);
  act(() => root!.render(<FlingHarness probe={probe} />));

  const scroller = probe.current!.scroller!;
  const totalSize = probe.current!.handle.totalSize;
  const maxScroll = totalSize - VIEWPORT_HEIGHT;
  Object.defineProperty(scroller, "clientHeight", { configurable: true, value: VIEWPORT_HEIGHT });
  Object.defineProperty(scroller, "scrollHeight", { configurable: true, value: totalSize });

  // Jump from top to middle in one huge +6000px wheel tick: must mount that window immediately.
  act(() => {
    scroller.scrollTop = 6000;
    scroller.dispatchEvent(new win.Event("scroll"));
  });
  let items = probe.current!.handle.virtualItems;
  expect(items[0]!.start).toBeLessThanOrEqual(6000);
  expect(items[items.length - 1]!.end).toBeGreaterThanOrEqual(6000 + VIEWPORT_HEIGHT);

  // Jump right into the bottom end-anchor zone (within 32px of maxScroll): must update scrollOffset immediately.
  const nearBottom = maxScroll - 32;
  act(() => {
    scroller.scrollTop = nearBottom;
    scroller.dispatchEvent(new win.Event("scroll"));
  });
  expect(probe.current!.handle.scrollOffset).toBe(nearBottom);

  // Scroll right to exact bottom: must also update immediately inside end-zone.
  act(() => {
    scroller.scrollTop = maxScroll;
    scroller.dispatchEvent(new win.Event("scroll"));
  });
  expect(probe.current!.handle.scrollOffset).toBe(maxScroll);
  items = probe.current!.handle.virtualItems;
  expect(items[items.length - 1]!.index).toBe(ROW_COUNT - 1);
});

test("useChatVirtualizer: a programmatic glide (Jump to latest) forwards every offset, coalescing only the reader's own scroll", () => {
  const { win, doc } = mountDom();
  const probe: { current: Probe | null } = { current: null };
  root = createRoot(doc.getElementById("root")!);
  act(() => root!.render(<FlingHarness probe={probe} />));

  const scroller = probe.current!.scroller!;
  const totalSize = probe.current!.handle.totalSize;
  Object.defineProperty(scroller, "clientHeight", { configurable: true, value: VIEWPORT_HEIGHT });
  Object.defineProperty(scroller, "scrollHeight", { configurable: true, value: totalSize });

  // The reader wheels to the middle (native scroll events, which the cushion may coalesce)...
  let offset = 6000;
  act(() => {
    scroller.scrollTop = offset;
    scroller.dispatchEvent(new win.Event("scroll"));
  });
  for (let tick = 0; tick < 4; tick += 1) {
    offset += 60;
    act(() => {
      scroller.scrollTop = offset;
      scroller.dispatchEvent(new win.Event("scroll"));
    });
  }
  // ...then Jump to latest glides through the transcript's one scroll writer in small steps (jumpWiring.ts
  // rideToLatest, scrollMotion.ts animateScroll). The virtualizer must see each of them, or it keeps a stale
  // offset through the glide and lands it late (chat-felt-scroll "jump to bottom" while streaming, PR #82751).
  for (let step = 0; step < 12; step += 1) {
    offset += 60;
    act(() => {
      writeScrollTop(scroller, offset, "glide");
      scroller.dispatchEvent(new win.Event("scroll"));
    });
    expect(probe.current!.handle.scrollOffset).toBe(offset);
  }
});

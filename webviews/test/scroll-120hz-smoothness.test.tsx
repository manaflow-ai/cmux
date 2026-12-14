// l10n-allow-file: benchmark and regression test fixtures.
// Deterministic 120Hz scrolling & interaction smoothness benchmark + regression suite.
// Exercises the real shipped webviews scroll hot paths against the 8.33 ms (120Hz) frame budget:
//   1. TanStackTranscript 120Hz scroll storm across a 500-row tool-heavy transcript (FSL / DOM reads / commits)
//   2. Concurrent streaming token burst + 120Hz reader scroll & hover plodding
//   3. Global scrollers.ts 120Hz wheel storm over deeply nested DOM nodes (layout reads on non-scrollers)
//   4. reportHostGlass (hostGlass.ts) under unrelated transcript scroll + virtualized row mutations
//   5. Home Channels useTimelineWindow 120Hz scroll storm across 500 messages (React commits / O(N) work)
import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
setDefaultTimeout(30_000);
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { installJsdomScroller } from "./support/jsdomScroller";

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
  localStorage: dom.window.localStorage,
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
  requestAnimationFrame: (callback: FrameRequestCallback) =>
    dom.window.requestAnimationFrame(() => callback(performance.now())),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 640;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 820 });
installJsdomScroller(dom.window as never, () => VIEWPORT);

const React = await import("react");
const { act, Profiler } = React;
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/VirtualTranscript");
const { installScrollingMarks, wheelTarget } = await import("../src/scrollers");
const { reportHostGlass } = await import("../src/ui/glass/hostGlass");
const { useTimelineWindow } = await import("../src/pages/home-channels/useTimelineWindow");

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

function percentile(sorted: readonly number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((sorted.length - 1) * p));
  return sorted[idx]!;
}

function summarize(samples: readonly number[]) {
  const sorted = [...samples].sort((a, b) => a - b);
  return {
    p50: Number(percentile(sorted, 0.5).toFixed(3)),
    p95: Number(percentile(sorted, 0.95).toFixed(3)),
    p99: Number(percentile(sorted, 0.99).toFixed(3)),
    max: Number((sorted.at(-1) ?? 0).toFixed(3)),
  };
}

function makeToolHeavyTranscript(rowCount: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  let turn = 0;
  while (rows.length < rowCount) {
    rows.push({
      id: `u-${turn}`,
      kind: "user",
      text: `Prompt ${turn}: audit scrolling and inspect files in webviews/src`,
      version: 1,
      at: 1000 + turn * 100,
    });
    if (rows.length >= rowCount) break;
    rows.push({
      id: `a-${turn}`,
      kind: "activity",
      title: `Read src/file-${turn}.ts`,
      status: "completed",
      version: 1,
      at: 1000 + turn * 100 + 10,
    } as AcpmuxRow);
    if (rows.length >= rowCount) break;
    rows.push({
      id: `m-${turn}`,
      kind: "assistant",
      text: `Turn ${turn} reply with inline \`code()\` and findings.\n\nSecond paragraph describing layout metrics.`,
      version: 1,
      at: 1000 + turn * 100 + 20,
    });
    if (rows.length >= rowCount) break;
    rows.push({
      id: `s-${turn}`,
      kind: "turnSummary",
      status: "completed",
      durationMs: 1200,
      version: 1,
      at: 1000 + turn * 100 + 30,
    } as AcpmuxRow);
    turn += 1;
  }
  return rows;
}

const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));

describe("120Hz webviews scrolling & interaction smoothness benchmark", () => {
  test("Scenario A: TanStackTranscript 120Hz scroll storm + concurrent streaming & hover plodding", async () => {
    const doc = dom.window.document;
    const host = doc.createElement("div");
    doc.getElementById("root")!.append(host);
    const root = createRoot(host);
    const rows = makeToolHeavyTranscript(500);
    const expanded = new Set<string>();
    let commits = 0;
    const onRender = () => {
      commits += 1;
    };

    const noop = () => {};
    const renderTranscript = (currentRows: readonly AcpmuxRow[], working = false) =>
      React.createElement(
        Profiler,
        { id: "transcript-120hz", onRender },
        React.createElement(VirtualTranscript, {
          rows: currentRows,
          sessionId: "bench-120hz",
          expanded,
          working,
          onToggleActivity: noop,
        }),
      );

    await act(async () => {
      root.render(renderTranscript(rows));
    });
    for (let i = 0; i < 3; i += 1) await act(async () => nextFrame());

    const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
    expect(scroller).toBeTruthy();

    // Scroll up into history so following disengages (the exact hot path when reading/plodding).
    const startTop = Math.max(2000, scroller.scrollHeight - VIEWPORT - 400);
    await act(async () => {
      scroller.scrollTop = startTop;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
    await act(async () => nextFrame());

    // Instrument DOM geometry reads (getBoundingClientRect), querySelectorAll, and write->read FSLs.
    const origRect = dom.window.Element.prototype.getBoundingClientRect;
    const origQsa = dom.window.Element.prototype.querySelectorAll;
    const origSetAttr = dom.window.Element.prototype.setAttribute;
    const origSetProp = dom.window.CSSStyleDeclaration.prototype.setProperty;

    let rectReads = 0;
    let rowQsaReads = 0;
    let dirtyWrite = false;
    let forcedSyncLayouts = 0;

    dom.window.Element.prototype.setAttribute = function (name: string, value: string) {
      dirtyWrite = true;
      return origSetAttr.call(this, name, value);
    };
    dom.window.CSSStyleDeclaration.prototype.setProperty = function (prop: string, val: string | null, prio?: string) {
      dirtyWrite = true;
      return origSetProp.call(this, prop, val, prio);
    };
    dom.window.Element.prototype.getBoundingClientRect = function () {
      rectReads += 1;
      if (dirtyWrite) {
        forcedSyncLayouts += 1;
        dirtyWrite = false;
      }
      if (this === scroller) {
        return {
          left: 0,
          top: 0,
          right: 820,
          bottom: VIEWPORT,
          width: 820,
          height: VIEWPORT,
          x: 0,
          y: 0,
        } as DOMRect;
      }
      if ((this as HTMLElement).classList?.contains("acpmux-row")) {
        const rawTop = Number.parseFloat((this as HTMLElement).style.top) || 0;
        const y = rawTop - scroller.scrollTop;
        return { left: 0, top: y, right: 820, bottom: y + 48, width: 820, height: 48, x: 0, y } as DOMRect;
      }
      return origRect.call(this);
    };
    dom.window.Element.prototype.querySelectorAll = function (selector: string) {
      if (selector.includes(".acpmux-row")) rowQsaReads += 1;
      return origQsa.call(this, selector);
    };

    try {
      commits = 0;
      const scrollFrameMs: number[] = [];
      const SCROLL_TICKS = 240;
      let pos = startTop;
      for (let i = 0; i < SCROLL_TICKS; i += 1) {
        // Simulate 120Hz trackpad plodding: alternating scroll up/down across rows.
        const step = i < 120 ? -24 : 20;
        pos = Math.max(40, pos + step);
        dirtyWrite = false;
        const t0 = performance.now();
        await act(async () => {
          scroller.scrollTop = pos;
          scroller.dispatchEvent(new dom.window.Event("scroll"));
        });
        scrollFrameMs.push(performance.now() - t0);
      }

      const scrollStats = summarize(scrollFrameMs);
      const scrollMetrics = {
        ticks: SCROLL_TICKS,
        commits,
        rectReads,
        rowQsaReads,
        forcedSyncLayouts,
        ...scrollStats,
      };

      // Concurrent streaming burst (40 token updates) interleaved with 120Hz scroll + pointer hover plodding.
      commits = 0;
      rectReads = 0;
      rowQsaReads = 0;
      forcedSyncLayouts = 0;
      const mixedFrameMs: number[] = [];
      let liveRows = [...rows];
      const thread = host.querySelector<HTMLDivElement>(".acpmux-thread");
      for (let i = 0; i < 60; i += 1) {
        pos = Math.max(40, pos - 18);
        dirtyWrite = false;
        const t0 = performance.now();
        await act(async () => {
          if (i % 2 === 0) {
            const last = liveRows[liveRows.length - 1]!;
            liveRows = [
              ...liveRows.slice(0, -1),
              {
                ...last,
                text: `${(last as { text?: string }).text ?? ""} token${i}`,
                version: (last.version ?? 1) + 1,
              },
            ];
            root.render(renderTranscript(liveRows, true));
          }
          scroller.scrollTop = pos;
          scroller.dispatchEvent(new dom.window.Event("scroll"));
          const mountedRow = thread?.querySelector<HTMLElement>(".acpmux-row");
          if (mountedRow) {
            mountedRow.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
          }
        });
        mixedFrameMs.push(performance.now() - t0);
      }
      const mixedStats = summarize(mixedFrameMs);
      const mixedMetrics = {
        ticks: 60,
        commits,
        rectReads,
        rowQsaReads,
        forcedSyncLayouts,
        ...mixedStats,
      };

      console.log("[BENCH-120HZ] Scenario A (TanStackTranscript 240 scroll ticks):", JSON.stringify(scrollMetrics));
      console.log("[BENCH-120HZ] Scenario A2 (Streaming + Scroll + Hover 60 ticks):", JSON.stringify(mixedMetrics));

      // Regression gates: zero DOM getBoundingClientRect / querySelectorAll / forced synchronous layouts during 120Hz scroll.
      expect(scrollMetrics.rectReads).toBe(0);
      expect(scrollMetrics.rowQsaReads).toBe(0);
      expect(scrollMetrics.forcedSyncLayouts).toBe(0);
      expect(mixedMetrics.rectReads).toBe(0);
      expect(mixedMetrics.rowQsaReads).toBe(0);
      expect(mixedMetrics.forcedSyncLayouts).toBe(0);
    } finally {
      dom.window.Element.prototype.getBoundingClientRect = origRect;
      dom.window.Element.prototype.querySelectorAll = origQsa;
      dom.window.Element.prototype.setAttribute = origSetAttr;
      dom.window.CSSStyleDeclaration.prototype.setProperty = origSetProp;
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });

  test("Scenario B: scrollers.ts 120Hz wheel storm over 24-deep nested transcript row DOM", () => {
    const wheelDom = new JSDOM("<!doctype html><html><body></body></html>", { pretendToBeVisual: true });
    const win = wheelDom.window as unknown as Window & typeof globalThis;
    const doc = win.document;

    const scroller = doc.createElement("div");
    scroller.style.overflowY = "auto";
    Object.defineProperty(scroller, "scrollHeight", { value: 20000, configurable: true });
    Object.defineProperty(scroller, "clientHeight", { value: 640, configurable: true });
    doc.body.append(scroller);

    // Build a realistic 24-deep markdown/code/tool row subtree inside the scroller.
    let leaf: HTMLElement = scroller;
    let nonScrollerLayoutReads = 0;
    for (let depth = 0; depth < 24; depth += 1) {
      const el = doc.createElement("div");
      el.style.overflowY = "visible";
      el.style.overflowX = "visible";
      Object.defineProperty(el, "scrollHeight", {
        get() {
          nonScrollerLayoutReads += 1;
          return 20;
        },
        configurable: true,
      });
      Object.defineProperty(el, "clientHeight", {
        get() {
          nonScrollerLayoutReads += 1;
          return 20;
        },
        configurable: true,
      });
      Object.defineProperty(el, "scrollWidth", {
        get() {
          nonScrollerLayoutReads += 1;
          return 400;
        },
        configurable: true,
      });
      Object.defineProperty(el, "clientWidth", {
        get() {
          nonScrollerLayoutReads += 1;
          return 400;
        },
        configurable: true,
      });
      leaf.append(el);
      leaf = el;
    }

    let computedStyleCalls = 0;
    const origGcs = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      computedStyleCalls += 1;
      return origGcs(el, pseudo);
    }) as typeof win.getComputedStyle;

    installScrollingMarks(doc);

    const frameMs: number[] = [];
    const WHEEL_TICKS = 240;
    for (let i = 0; i < WHEEL_TICKS; i += 1) {
      const event = new win.WheelEvent("wheel", { deltaY: 16, bubbles: true, cancelable: true });
      const t0 = performance.now();
      leaf.dispatchEvent(event);
      frameMs.push(performance.now() - t0);
    }

    // Verify wheelTarget still returns the scroller accurately without layout reads on non-scrollers.
    const probe = new win.WheelEvent("wheel", { deltaY: 16, bubbles: true });
    Object.defineProperty(probe, "composedPath", {
      value: () => [leaf, leaf.parentElement!, scroller],
    });
    expect(wheelTarget(probe)).toBe(scroller);

    const metrics = {
      ticks: WHEEL_TICKS,
      nonScrollerLayoutReads,
      computedStyleCalls,
      ...summarize(frameMs),
    };
    console.log("[BENCH-120HZ] Scenario B (scrollers.ts 240 wheel ticks x 24-deep DOM):", JSON.stringify(metrics));

    wheelDom.window.close();
    // Regression gate: non-scrolling ancestors in composedPath must trigger zero layout reads.
    expect(metrics.nonScrollerLayoutReads).toBe(0);
    expect(metrics.computedStyleCalls).toBeLessThan(WHEEL_TICKS);
  });

  test("Scenario C: hostGlass.ts under 120Hz unrelated transcript scroll + virtualized row mutations", async () => {
    const glassDom = new JSDOM("<!doctype html><html><body><main id=app></main></body></html>", {
      pretendToBeVisual: true,
    });
    const win = glassDom.window as unknown as Window & typeof globalThis;
    const doc = win.document;
    Object.defineProperty(win, "CSS", { value: { supports: () => false }, configurable: true });
    (win as unknown as { ResizeObserver: unknown }).ResizeObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    };
    doc.documentElement.setAttribute("data-cmux-see-through", "");

    const app = doc.getElementById("app")!;
    const transcript = doc.createElement("div");
    transcript.className = "acpmux-scroll";
    app.append(transcript);

    // Mount 4 floating glass surfaces OUTSIDE the transcript scroller (Session Info, floating bars, jump pill).
    let glassRectReads = 0;
    let glassStyleReads = 0;
    for (let i = 0; i < 4; i += 1) {
      const surface = doc.createElement("aside");
      surface.className = "ui-glass";
      surface.setAttribute("data-host-glass", "popover");
      surface.style.borderTopLeftRadius = "12px";
      const top = 60 + i * 160;
      surface.getBoundingClientRect = () => {
        glassRectReads += 1;
        return { left: 40, top, right: 240, bottom: top + 120, width: 200, height: 120, x: 40, y: top } as DOMRect;
      };
      app.append(surface);
    }

    const origGcs = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      if (el.hasAttribute("data-host-glass")) glassStyleReads += 1;
      return origGcs(el, pseudo);
    }) as typeof win.getComputedStyle;

    let rafCallbacks = 0;
    const origRaf = win.requestAnimationFrame.bind(win);
    win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      rafCallbacks += 1;
      return origRaf(cb);
    }) as typeof win.requestAnimationFrame;

    const stop = reportHostGlass(doc, () => Promise.resolve());
    const waitFrames = (n: number) =>
      new Promise<void>((resolve) => {
        const step = (left: number) => (left === 0 ? resolve() : origRaf(() => step(left - 1)));
        step(n);
      });
    // Let initial hostGlass settle.
    await waitFrames(8);

    // Reset counters after initial settle, then fire 60 transcript scroll events + 30 virtualized row mutations.
    glassRectReads = 0;
    glassStyleReads = 0;
    rafCallbacks = 0;

    const t0 = performance.now();
    for (let i = 0; i < 60; i += 1) {
      transcript.dispatchEvent(new win.Event("scroll"));
      if (i % 2 === 0) {
        const row = doc.createElement("div");
        row.className = "acpmux-row";
        row.innerHTML = "<span>streamed row content</span>";
        transcript.append(row);
        if (transcript.children.length > 20) transcript.firstElementChild?.remove();
      }
      await waitFrames(1);
    }
    await waitFrames(4);
    const totalMs = Number((performance.now() - t0).toFixed(2));

    const metrics = {
      scrollEvents: 60,
      rowMutations: 30,
      rafWakeups: rafCallbacks,
      glassRectReads,
      glassStyleReads,
      totalMs,
    };
    console.log("[BENCH-120HZ] Scenario C (hostGlass during transcript scroll + row mounts):", JSON.stringify(metrics));

    stop();
    glassDom.window.close();
    // Regression gates: unrelated transcript scrolling & row mounts must not wake hostGlass or measure glass surfaces.
    expect(metrics.rafWakeups).toBe(0);
    expect(metrics.glassRectReads).toBe(0);
    expect(metrics.glassStyleReads).toBe(0);
  });

  test("Scenario D: Home Channels useTimelineWindow 120Hz scroll storm across 500 messages", async () => {
    const doc = dom.window.document;
    const host = doc.createElement("div");
    doc.getElementById("root")!.append(host);
    const root = createRoot(host);

    const rows = Array.from({ length: 500 }, (_, i) => ({ key: `msg-${i}`, estimate: 72 }));
    let commits = 0;
    let scrollerEl: HTMLDivElement | null = null;
    let handleScroll: (() => boolean) | undefined;

    function TimelineHarness() {
      const win = useTimelineWindow(rows, "conv-1");
      handleScroll = win.onScroll;
      return React.createElement(
        "div",
        {
          ref: (el: HTMLDivElement | null) => {
            win.scroller.current = el;
            scrollerEl = el;
          },
          style: { height: "640px", overflowY: "auto" },
        },
        React.createElement("div", { style: { height: `${win.total}px` } }, win.items.length),
      );
    }

    await act(async () => {
      root.render(
        React.createElement(
          Profiler,
          {
            id: "timeline-120hz",
            onRender: () => {
              commits += 1;
            },
          },
          React.createElement(TimelineHarness),
        ),
      );
    });

    expect(scrollerEl).toBeTruthy();
    Object.defineProperty(scrollerEl!, "scrollHeight", { value: 500 * 72, configurable: true });
    Object.defineProperty(scrollerEl!, "clientHeight", { value: 640, configurable: true });

    // Start scrolled up in history, then simulate 240 120Hz wheel/scroll ticks of 12px each (2880px travel).
    commits = 0;
    const frameMs: number[] = [];
    const TICKS = 240;
    let top = 25000;
    for (let i = 0; i < TICKS; i += 1) {
      top = Math.max(0, top - 12);
      const t0 = performance.now();
      await act(async () => {
        scrollerEl!.scrollTop = top;
        handleScroll?.();
      });
      frameMs.push(performance.now() - t0);
    }

    const metrics = {
      ticks: TICKS,
      commits,
      ...summarize(frameMs),
    };
    console.log("[BENCH-120HZ] Scenario D (useTimelineWindow 240 scroll ticks):", JSON.stringify(metrics));

    await act(async () => {
      root.unmount();
    });
    host.remove();
    // Regression gate: 240 x 12px scroll ticks (2880px travel) must coalesce into <= 20 window commits, not 240.
    expect(metrics.commits).toBeLessThanOrEqual(20);
  });
});

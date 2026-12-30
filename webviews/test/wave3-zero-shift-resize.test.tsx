// Wave 3 zero-shift regression tests proving synchronous pre-paint (Phase-1 read + Phase-2 flushSync)
// layout updates and 0-size hidden-tab resilience across:
// 1. Chief Usage charts (pages/chief-usage/charts.tsx)
// 2. Global NoticeDeck (ui/NoticeDeck.tsx)
// 3. Artifacts TextPreview (pages/artifacts/TextPreview.tsx)
// 4. GitHub ChecksDashboard (pages/github/ChecksDashboard.tsx)
// 5. Agent Chat TaskGoalStrip (agent-session/acpmux/TaskGoalStrip.tsx)
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type MockROEntry = {
  target: Element;
  contentRect?: { width: number; height: number };
};

type MockRORecord = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
  disconnected: boolean;
};

const roRecords: MockRORecord[] = [];
let queuedRafs: FrameRequestCallback[] = [];

class FakeResizeObserver {
  readonly rec: MockRORecord;
  constructor(callback: ResizeObserverCallback) {
    this.rec = { callback, targets: new Set(), disconnected: false };
    roRecords.push(this.rec);
  }
  observe(target: Element) {
    this.rec.targets.add(target);
  }
  unobserve(target: Element) {
    this.rec.targets.delete(target);
  }
  disconnect() {
    this.rec.targets.clear();
    this.rec.disconnected = true;
  }
}

function fireResize(entries: MockROEntry[]) {
  const full = entries.map(
    (entry) =>
      ({
        target: entry.target,
        contentRect: {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          height: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          right: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          bottom: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          toJSON() {},
        },
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roRecords) {
    const matched = full.filter((e) => rec.targets.has(e.target));
    if (matched.length > 0) rec.callback(matched, rec as unknown as ResizeObserver);
  }
}

const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const fakeRaf = (cb: FrameRequestCallback): number => {
  queuedRafs.push(cb);
  return queuedRafs.length;
};
const fakeCaf = () => {};

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  FocusEvent: dom.window.FocusEvent,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: FakeResizeObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.assign(dom.window, {
  ResizeObserver: FakeResizeObserver,
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
});

const { LineChart } = await import("../src/pages/chief-usage/charts");
const { NoticeDeck } = await import("../src/ui/NoticeDeck");
const { TextPreview } = await import("../src/pages/artifacts/TextPreview");
const { ChecksDashboard } = await import("../src/pages/github/ChecksDashboard");
const { TaskGoalStrip } = await import("../src/agent-session/acpmux/TaskGoalStrip");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => activeRoot!.unmount());
    activeRoot = null;
  }
  dom.window.document.getElementById("root")!.innerHTML = "";
  queuedRafs = [];
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 3: pre-paint zero-shift resize & 0-size hidden-tab guards", () => {
  test("chief-usage LineChart measures initial clientWidth before first paint and commits resize synchronously via flushSync", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let boxWidth = 480;
    const origCreate = dom.window.document.createElement.bind(dom.window.document);
    dom.window.document.createElement = ((tag: string, opts?: ElementCreationOptions) => {
      const el = origCreate(tag, opts);
      if (tag === "div") {
        Object.defineProperty(el, "clientWidth", { configurable: true, get: () => boxWidth });
      }
      return el;
    }) as typeof dom.window.document.createElement;

    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;

    try {
      act(() => {
        activeRoot!.render(
          <LineChart
            series={[
              {
                t: 1_700_000_000_000,
                input: 10,
                cache_read: 5,
                cache_write: 0,
                output: 5,
                usd: 0.1,
                hit: 0.5,
                units: 1,
                turns: 1,
                ms_p50: 100,
                ms_p95: 200,
              },
              {
                t: 1_700_003_600_000,
                input: 20,
                cache_read: 10,
                cache_write: 0,
                output: 10,
                usd: 0.2,
                hit: 0.6,
                units: 2,
                turns: 2,
                ms_p50: 120,
                ms_p95: 250,
              },
            ]}
            bucket="hour"
            strings={strings}
            measure="usd"
          />,
        );
      });

      const chart = mount.querySelector<HTMLElement>(".cu-chart")!;
      const svg = chart.querySelector("svg")!;
      // Must already draw at 480px on first paint (NOT hardcoded 640px fallback)!
      expect(svg.getAttribute("width")).toBe("480");

      // Pane widens to 820px -> call fireResize directly (NO act()) to prove synchronous pre-paint flushSync!
      boxWidth = 820;
      fireResize([{ target: chart, contentRect: { width: 820, height: 120 } }]);
      expect(svg.getAttribute("width")).toBe("820");
    } finally {
      dom.window.document.createElement = origCreate;
    }
  });

  test("NoticeDeck ignores 0-width hidden deliveries and commits width resizes synchronously via flushSync", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let cardHeight = 44;
    let measureCalls = 0;

    act(() => {
      activeRoot!.render(
        <NoticeDeck
          entries={[
            {
              spec: { id: "n1", title: "Saved", tone: "info" },
              shownAt: 1,
              dismiss: () => {},
            } as never,
          ]}
          draw={(entry) => <div className="notice-inner">{entry.spec.title}</div>}
        />,
      );
    });

    const deck = mount.querySelector<HTMLElement>(".ui-notice-deck")!;
    const card = mount.querySelector<HTMLElement>(".notice-inner")!;
    expect(deck).toBeTruthy();
    Object.defineProperty(card, "offsetHeight", {
      configurable: true,
      get: () => {
        measureCalls += 1;
        return cardHeight;
      },
    });

    // Establish initial non-zero width (340px).
    fireResize([{ target: deck, contentRect: { width: 340, height: 60 } }]);
    const callsAfter340 = measureCalls;
    expect(callsAfter340).toBeGreaterThan(0);

    // Hidden/parked tab reports 0 width -> must NOT trigger a re-measure at 0 width!
    fireResize([{ target: deck, contentRect: { width: 0, height: 0 } }]);
    expect(measureCalls).toBe(callsAfter340);

    // Pane narrows to 240px (wrapping text to 72px tall) -> must commit synchronously WITHOUT act()!
    cardHeight = 72;
    fireResize([{ target: deck, contentRect: { width: 240, height: 80 } }]);
    expect(measureCalls).toBeGreaterThan(callsAfter340);
  });

  test("Artifacts TextPreview ignores 0-height hidden deliveries and commits resize synchronously via flushSync", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    // TanStack Virtual reads offsetHeight on the scroller and lines (as in virtualSizes.ts).
    let scrollerHeight = 180;
    const origOffsetHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "offsetHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("artifacts-text")) return scrollerHeight;
        if (this.classList.contains("artifacts-text-line")) return 18;
        return 0;
      },
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("artifacts-text")) return scrollerHeight;
        if (this.classList.contains("artifacts-text-line")) return 18;
        return 0;
      },
    });

    try {
      const lines = Array.from({ length: 120 }, (_, i) => `line ${i}`);
      act(() => {
        activeRoot!.render(<TextPreview lines={lines} trailingNewline={false} />);
      });

      const scroller = mount.querySelector<HTMLElement>(".artifacts-text")!;
      expect(scroller).toBeTruthy();
      const mountedAt180 = mount.querySelectorAll("[data-text-line]").length;
      expect(mountedAt180).toBeGreaterThan(10);

      // Grow viewport to 540px and fire ResizeObserver directly (NO act()) -> overscan grows synchronously!
      scrollerHeight = 540;
      fireResize([{ target: scroller, contentRect: { width: 600, height: 540 } }]);
      const mountedAt540 = mount.querySelectorAll("[data-text-line]").length;
      expect(mountedAt540).toBeGreaterThan(mountedAt180);

      // Hiding/parking the tab delivers height 0 -> must NOT shrink overscan or collapse mounted lines!
      fireResize([{ target: scroller, contentRect: { width: 0, height: 0 } }]);
      expect(mount.querySelectorAll("[data-text-line]").length).toBe(mountedAt540);
    } finally {
      if (origOffsetHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", origOffsetHeight);
      if (origClientHeight) Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });

  test("ChecksDashboard switches column count synchronously pre-paint on resize without act()", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let gridColumns = "1fr";
    const origGCS = dom.window.getComputedStyle.bind(dom.window);
    const patchedGCS = ((el: Element, pseudo?: string | null) => {
      const style = origGCS(el, pseudo);
      if (el.classList.contains("gh-ci-probe")) {
        return new Proxy(style, {
          get(target, prop) {
            if (prop === "gridTemplateColumns") return gridColumns;
            const v = Reflect.get(target, prop);
            return typeof v === "function" ? v.bind(target) : v;
          },
        });
      }
      return style;
    }) as typeof dom.window.getComputedStyle;
    dom.window.getComputedStyle = patchedGCS;
    scope.getComputedStyle = patchedGCS;

    const strings = {
      language: "en",
      t: (key: string) => key,
      format: (key: string) => key,
    } as never;

    try {
      act(() => {
        activeRoot!.render(
          <ChecksDashboard
            checks={{
              head: "abc",
              settled: true,
              jobs: [
                {
                  id: 1,
                  name: "build",
                  workflow: "CI",
                  state: "failed",
                  startedAt: "2026-01-01T00:00:00Z",
                  completedAt: "2026-01-01T00:01:00Z",
                  url: "https://x/1",
                },
                {
                  id: 2,
                  name: "test",
                  workflow: "CI",
                  state: "failed",
                  startedAt: "2026-01-01T00:00:00Z",
                  completedAt: "2026-01-01T00:01:00Z",
                  url: "https://x/2",
                },
              ],
            }}
            rerun={{ kind: "idle" } as never}
            store={{ rerunFailed: () => {} } as never}
            strings={strings}
            now={() => 1_700_000_000_000}
            open={() => {}}
          />,
        );
      });

      const list = mount.querySelector<HTMLElement>(".gh-ci-list")!;
      expect(list).toBeTruthy();
      expect(mount.querySelectorAll(".gh-ci-rows:not(.gh-ci-probe)")).toHaveLength(2);

      // Pane widens -> 2 columns: call fireResize directly (NO act()) -> rows pair into 1 line synchronously!
      gridColumns = "300px 300px";
      fireResize([{ target: list, contentRect: { width: 760, height: 400 } }]);
      expect(mount.querySelectorAll(".gh-ci-rows:not(.gh-ci-probe)")).toHaveLength(1);

      // Hidden/parked tab (0 width) with collapsed probe -> must NOT snap back to 1 column!
      gridColumns = "1fr";
      fireResize([{ target: list, contentRect: { width: 0, height: 0 } }]);
      expect(mount.querySelectorAll(".gh-ci-rows:not(.gh-ci-probe)")).toHaveLength(1);
    } finally {
      dom.window.getComputedStyle = origGCS;
      scope.getComputedStyle = origGCS;
    }
  });

  test("TaskGoalStrip updates cut state synchronously pre-paint on width resize and ignores 0-width hidden deliveries", () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    act(() => {
      activeRoot!.render(
        <TaskGoalStrip
          goal={{
            objective: "Keep the pane resize completely free of layout shifts across all surfaces",
            status: "active",
          }}
          command={async () => {}}
          now={() => 1_700_000_000_000}
        />,
      );
    });

    const text = mount.querySelector<HTMLElement>(".acpmux-goal-objective")!;
    expect(text).toBeTruthy();
    let clientW = 400;
    Object.defineProperty(text, "clientWidth", { configurable: true, get: () => clientW });
    Object.defineProperty(text, "scrollWidth", { configurable: true, get: () => 260 });

    // Wide pane -> not cut (no tooltip trigger wrapper / data-cut).
    fireResize([{ target: text, contentRect: { width: 400, height: 20 } }]);
    expect(mount.querySelector(".acpmux-goal-toggle")?.hasAttribute("data-base-ui-tooltip-trigger")).toBe(false);

    // Narrow pane (120px < 260px) -> call fireResize directly (NO act()) -> must mark cut synchronously!
    clientW = 120;
    fireResize([{ target: text, contentRect: { width: 120, height: 20 } }]);
    expect(mount.querySelector(".acpmux-goal-toggle")?.hasAttribute("data-base-ui-tooltip-trigger")).toBe(true);

    // Hidden/parked tab (0 width) -> must NOT clear cut state!
    clientW = 0;
    fireResize([{ target: text, contentRect: { width: 0, height: 0 } }]);
    expect(mount.querySelector(".acpmux-goal-toggle")?.hasAttribute("data-base-ui-tooltip-trigger")).toBe(true);
  });
});

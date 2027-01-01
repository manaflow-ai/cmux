// l10n-allow-file: test fixture rows, not shipped UI.
// Regression tests for doubled-up / overlapping transcript rows on load, tab return, unpark,
// zero-width hidden layout, and overscan above-fold row growth.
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
let simulatedClientWidth = 760;
const rowHeights = new Map<string, number | undefined>();
const observers: { cb: ResizeObserverCallback; targets: Set<Element> }[] = [];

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
    private entry: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.entry = { cb, targets: new Set() };
      observers.push(this.entry);
    }
    observe(el: Element) {
      this.entry.targets.add(el);
    }
    unobserve(el: Element) {
      this.entry.targets.delete(el);
    }
    disconnect() {
      this.entry.targets.clear();
    }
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
(dom.window as unknown as { ResizeObserver: unknown }).ResizeObserver = replacements.ResizeObserver;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
installTranscriptScrollHeight(dom.window);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => simulatedClientWidth,
});
const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
const origClientRects = dom.window.HTMLElement.prototype.getClientRects;
dom.window.HTMLElement.prototype.getBoundingClientRect = function () {
  if (this.classList?.contains("acpmux-scroll")) {
    return {
      top: 0,
      bottom: 800,
      left: 0,
      right: simulatedClientWidth,
      width: simulatedClientWidth,
      height: 800,
      x: 0,
      y: 0,
      toJSON() {},
    } as DOMRect;
  }
  const rowId = this.getAttribute?.("data-row-id");
  if (rowId && rowHeights.has(rowId)) {
    const h = rowHeights.get(rowId);
    if (h === undefined) {
      return { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0, x: 0, y: 0, toJSON() {} } as DOMRect;
    }
    return {
      top: 0,
      bottom: h,
      left: 0,
      right: simulatedClientWidth,
      width: simulatedClientWidth,
      height: h,
      x: 0,
      y: 0,
      toJSON() {},
    } as DOMRect;
  }
  return origRect.call(this);
};
dom.window.HTMLElement.prototype.getClientRects = function () {
  const rowId = this.getAttribute?.("data-row-id");
  if (rowId && rowHeights.has(rowId)) {
    const h = rowHeights.get(rowId);
    if (h === undefined) return [] as unknown as DOMRectList;
    return [this.getBoundingClientRect()] as unknown as DOMRectList;
  }
  return origClientRects ? origClientRects.call(this) : ([] as unknown as DOMRectList);
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { createWarmTabRetentionTimer, setHiddenReleasePolicy } =
  await import("../src/agent-session/acpmux/transcript/hiddenReleasePolicy");

afterAll(async () => {
  dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
  if (origClientRects) dom.window.HTMLElement.prototype.getClientRects = origClientRects;
  await teardownDom(saved, { window: dom.window, scope });
});

const parseTop = (el: HTMLElement): number => {
  const t = el.style.transform || el.style.top || "";
  const m = /translateY\((-?[\d.]+)px\)/.exec(t) ?? /(-?[\d.]+)px/.exec(t);
  return m ? Number(m[1]) : Number.NaN;
};

const makeReply = (id: string, text: string, version = 1): AcpmuxRow => ({
  id,
  frame: id,
  kind: "assistant",
  text,
  version,
  at: 0,
});

const flushFrames = async () => {
  for (let i = 0; i < 3; i += 1) {
    await act(async () => {
      await new Promise((r) => setTimeout(r, 0));
    });
  }
};

const assertNoRowOverlap = (stage: HTMLElement, heights: Map<string, number | undefined>) => {
  const nodes = [...stage.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")]
    .map((el) => ({
      id: el.dataset.rowId!,
      top: parseTop(el),
      height: heights.get(el.dataset.rowId!) ?? 0,
    }))
    .sort((a, b) => a.top - b.top);
  expect(nodes.length).toBeGreaterThan(1);
  for (let i = 0; i + 1 < nodes.length; i += 1) {
    const cur = nodes[i]!;
    const next = nodes[i + 1]!;
    expect(next.top).toBeGreaterThanOrEqual(cur.top + cur.height - 1);
  }
};

test("returning to a chat after a cached row grew from 32px to 950px never overlaps rows beneath it", async () => {
  simulatedClientWidth = 760;
  rowHeights.clear();
  const stage = dom.window.document.createElement("div");
  dom.window.document.body.append(stage);
  const root = createRoot(stage);
  const expanded = new Set<string>();

  const rowsA1 = [
    makeReply("a-0", "Short status line", 1),
    makeReply("a-1", "Initially one short line", 1),
    makeReply("a-2", "Following update 1", 1),
    makeReply("a-3", "Following update 2", 1),
    makeReply("a-4", "Following update 3", 1),
  ];
  const rowsB = [makeReply("b-0", "Other chat row", 1)];
  for (const r of [...rowsA1, ...rowsB]) rowHeights.set(r.id, 32);

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript streams sessionId="chat-a" rows={rowsA1} expanded={expanded} onToggleActivity={() => {}} />,
      );
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);

    // Switch away to chat B.
    await act(async () => {
      root.render(
        <VirtualTranscript streams sessionId="chat-b" rows={rowsB} expanded={expanded} onToggleActivity={() => {}} />,
      );
    });
    await flushFrames();

    // While away, row a-1 grew from 32px to 950px under the same rowFrameKey with bumped version.
    rowHeights.set("a-1", 950);
    const rowsA2 = [
      rowsA1[0]!,
      makeReply("a-1", "Back at full velocity\n".repeat(45), 2),
      rowsA1[2]!,
      rowsA1[3]!,
      rowsA1[4]!,
    ];

    // Switch back to chat A: stale 32px cache entry must be invalidated and remeasured before paint.
    await act(async () => {
      root.render(
        <VirtualTranscript streams sessionId="chat-a" rows={rowsA2} expanded={expanded} onToggleActivity={() => {}} />,
      );
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);
  } finally {
    await act(async () => root.unmount());
    stage.remove();
  }
});

test("unparking a released tab after a row grew from 32px to 950px never overlaps rows beneath it", async () => {
  simulatedClientWidth = 760;
  rowHeights.clear();
  const stage = dom.window.document.createElement("div");
  dom.window.document.body.append(stage);
  const root = createRoot(stage);
  const expanded = new Set<string>();

  const rows1 = [
    makeReply("u-0", "Lead line", 1),
    makeReply("u-1", "Short line before streaming completed", 1),
    makeReply("u-2", "Next message 1", 1),
    makeReply("u-3", "Next message 2", 1),
  ];
  for (const r of rows1) rowHeights.set(r.id, 32);

  const setVisibility = (state: DocumentVisibilityState) => {
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => state,
    });
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  };

  try {
    setVisibility("visible");
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="chat-park"
          rows={rows1}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);

    // Hide the tab with zero warm-tab retention so useHiddenRelease releases its rows immediately.
    const restorePolicy = setHiddenReleasePolicy(dom.window.document, {
      retentionMs: 0,
      timer: createWarmTabRetentionTimer(dom.window as unknown as Window),
    });
    try {
      await act(async () => {
        setVisibility("hidden");
        await new Promise((resolve) => setTimeout(resolve, 0));
      });
    } finally {
      restorePolicy();
    }
    await flushFrames();
    expect(stage.querySelector("[data-rows-released]")).not.toBeNull();
    expect(stage.querySelectorAll("[data-row-id]").length).toBe(0);

    // Row u-1 finishes streaming to 950px while the tab is hidden & released.
    rowHeights.set("u-1", 950);
    const rows2 = [rows1[0]!, makeReply("u-1", "Long bullet report\n".repeat(45), 2), rows1[2]!, rows1[3]!];
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="chat-park"
          rows={rows2}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });
    await flushFrames();

    // Unpark (visibilitychange -> visible): must remeasure u-1 before paint with zero overlap.
    await act(async () => {
      setVisibility("visible");
    });
    await flushFrames();
    expect(stage.querySelector("[data-rows-released]")).toBeNull();
    assertNoRowOverlap(stage, rowHeights);
  } finally {
    setVisibility("visible");
    await act(async () => root.unmount());
    stage.remove();
  }
});

test("returning to a parked-drawn tab where a row grew while hidden never overlaps rows beneath it", async () => {
  simulatedClientWidth = 760;
  rowHeights.clear();
  const stage = dom.window.document.createElement("div");
  dom.window.document.body.append(stage);
  const root = createRoot(stage);
  const expanded = new Set<string>();

  const rows1 = [
    makeReply("p-0", "Lead line", 1),
    makeReply("p-1", "Short line before streaming completed", 1),
    makeReply("p-2", "Next message 1", 1),
    makeReply("p-3", "Next message 2", 1),
  ];
  for (const r of rows1) rowHeights.set(r.id, 32);

  const setVisibility = (state: DocumentVisibilityState) => {
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => state,
    });
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  };

  try {
    setVisibility("visible");
    (dom.window as unknown as { __cmuxDrawnAway?: { away?: boolean } }).__cmuxDrawnAway = { away: false };
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="chat-drawn-park"
          rows={rows1}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);

    // Park drawn: visibilityState becomes "hidden", but pageDrawn stays true so rows stay mounted.
    (dom.window as unknown as { __cmuxDrawnAway?: { away?: boolean } }).__cmuxDrawnAway = { away: true };
    await act(async () => {
      setVisibility("hidden");
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    await flushFrames();
    expect(stage.querySelector("[data-rows-released]")).toBeNull();

    // Row p-1 grows to 950px while parked drawn without ResizeObserver firing.
    rowHeights.set("p-1", 950);
    const rows2 = [rows1[0]!, makeReply("p-1", "Long bullet report\n".repeat(45), 2), rows1[2]!, rows1[3]!];
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="chat-drawn-park"
          rows={rows2}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });
    await flushFrames();

    // Return to tab: visibilityState becomes "visible"; stale row p-1 must be remeasured with zero overlap.
    (dom.window as unknown as { __cmuxDrawnAway?: { away?: boolean } }).__cmuxDrawnAway = { away: false };
    await act(async () => {
      setVisibility("visible");
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);
  } finally {
    delete (dom.window as unknown as { __cmuxDrawnAway?: { away?: boolean } }).__cmuxDrawnAway;
    setVisibility("visible");
    await act(async () => root.unmount());
    stage.remove();
  }
});

test("mounting while hidden/zero-width does not poison itemSizeCache when the pane becomes visible", async () => {
  simulatedClientWidth = 0;
  rowHeights.clear();
  const stage = dom.window.document.createElement("div");
  dom.window.document.body.append(stage);
  const root = createRoot(stage);
  const expanded = new Set<string>();

  const rows = [
    makeReply("z-0", "Header line", 1),
    makeReply("z-1", "Tall report\n".repeat(40), 1),
    makeReply("z-2", "After tall report 1", 1),
    makeReply("z-3", "After tall report 2", 1),
  ];
  // While hidden, getClientRects() is empty (`undefined` drawn height).
  for (const r of rows) rowHeights.set(r.id, undefined);

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript streams sessionId="chat-zero" rows={rows} expanded={expanded} onToggleActivity={() => {}} />,
      );
    });
    await flushFrames();

    // Now the pane becomes visible at 760px width with z-1 laid out at 920px.
    simulatedClientWidth = 760;
    rowHeights.set("z-0", 36);
    rowHeights.set("z-1", 920);
    rowHeights.set("z-2", 60);
    rowHeights.set("z-3", 60);

    // Fire ResizeObserver on scroller / rows to simulate becoming visible & laid out.
    await act(async () => {
      for (const obs of observers) {
        const entries: ResizeObserverEntry[] = [];
        for (const target of obs.targets) {
          if (!target.isConnected) continue;
          const rect = (target as HTMLElement).getBoundingClientRect();
          entries.push({
            target,
            contentRect: rect,
            borderBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
            contentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
            devicePixelContentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
          } as unknown as ResizeObserverEntry);
        }
        if (entries.length > 0) obs.cb(entries, {} as ResizeObserver);
      }
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);
  } finally {
    await act(async () => root.unmount());
    stage.remove();
  }
});

test("overscan row above the visible range growing into view shifts rows beneath it with zero overlap", async () => {
  simulatedClientWidth = 760;
  rowHeights.clear();
  const stage = dom.window.document.createElement("div");
  dom.window.document.body.append(stage);
  const root = createRoot(stage);
  const expanded = new Set<string>();

  // Create enough rows so row 12 is in overscan just above the visible viewport (scrollTop ~ 600px).
  const rows: AcpmuxRow[] = [];
  for (let i = 0; i < 30; i += 1) {
    const id = `o-${i}`;
    rows.push(makeReply(id, `Message ${i}`, 1));
    rowHeights.set(id, 44);
  }

  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          sessionId="chat-overscan"
          rows={rows}
          expanded={expanded}
          onToggleActivity={() => {}}
        />,
      );
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);

    // Find the first mounted overscan row whose top is strictly above scrollTop (above range.startIndex).
    const scrollerEl = stage.querySelector<HTMLElement>(".acpmux-scroll")!;
    const mounted = Array.from(stage.querySelectorAll<HTMLElement>("[data-row-id]"));
    const aboveRow = mounted.find((el) => {
      const top = Number.parseFloat(el.style.top || "0");
      return top + 44 < scrollerEl.scrollTop;
    });
    expect(aboveRow).toBeDefined();
    const aboveId = aboveRow!.getAttribute("data-row-id")!;

    // Grow that overscan row from 44px to 950px so it crosses down into the visible viewport,
    // and deliver a ResizeObserver entry for it.
    rowHeights.set(aboveId, 950);
    await act(async () => {
      for (const obs of observers) {
        if (!obs.targets.has(aboveRow!)) continue;
        const rect = aboveRow!.getBoundingClientRect();
        obs.cb(
          [
            {
              target: aboveRow!,
              contentRect: rect,
              borderBoxSize: [{ blockSize: 950, inlineSize: 760 }],
              contentBoxSize: [{ blockSize: 950, inlineSize: 760 }],
              devicePixelContentBoxSize: [{ blockSize: 950, inlineSize: 760 }],
            } as unknown as ResizeObserverEntry,
          ],
          {} as ResizeObserver,
        );
      }
    });
    await flushFrames();
    assertNoRowOverlap(stage, rowHeights);
  } finally {
    await act(async () => root.unmount());
    stage.remove();
  }
});

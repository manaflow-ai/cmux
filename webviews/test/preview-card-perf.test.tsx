import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { PreviewCard } from "../src/agent-session/acpmux/threadMinimap/PreviewCard";
import { resetTimeLabelCache, timeLabel } from "../src/agent-session/acpmux/threadMinimap/previewCardTime";
import { intl } from "../src/ui/intl";

test("timeLabel uses a bounded minute-keyed LRU cache across hover renders", () => {
  resetTimeLabelCache();
  let formatCalls = 0;
  const origDateTimeFormat = intl.DateTimeFormat;
  intl.DateTimeFormat = ((...args: Parameters<typeof origDateTimeFormat>) => {
    const inner = origDateTimeFormat(...args);
    return {
      format(date?: Date | number) {
        formatCalls += 1;
        return inner.format(date);
      },
      resolvedOptions: () => inner.resolvedOptions(),
    } as unknown as Intl.DateTimeFormat;
  }) as typeof intl.DateTimeFormat;

  try {
    const baseMinute = 1_700_000_040_000;
    // Different seconds in the same minute share a single formatted entry.
    const first = timeLabel(baseMinute);
    expect(timeLabel(baseMinute + 15_000)).toBe(first);
    expect(timeLabel(baseMinute + 59_000)).toBe(first);
    expect(formatCalls).toBe(1);

    // 256 distinct minutes fit in cache; revisiting them stays a cache hit.
    for (let m = 1; m < 256; m += 1) timeLabel(baseMinute + m * 60_000);
    expect(formatCalls).toBe(256);
    expect(timeLabel(baseMinute)).toBe(first);
    expect(formatCalls).toBe(256);

    // Inserting a 257th minute evicts the least-recently-used entry (minute 1, since minute 0 was just touched).
    timeLabel(baseMinute + 256 * 60_000);
    expect(formatCalls).toBe(257);
    expect(timeLabel(baseMinute)).toBe(first);
    expect(formatCalls).toBe(257);
    timeLabel(baseMinute + 60_000);
    expect(formatCalls).toBe(258);
  } finally {
    intl.DateTimeFormat = origDateTimeFormat;
    resetTimeLabelCache();
  }
});

test("PreviewCard consolidates ResizeObserver and avoids second offsetParent read on mount", async () => {
  const dom = new JSDOM(
    '<!doctype html><html><body><div id="layer"><div id="scroller"><div id="rail"></div></div></div></body></html>',
  );
  const win = dom.window as unknown as Window & typeof globalThis;
  const savedWindow = globalThis.window;
  const savedDocument = globalThis.document;
  const savedResizeObserver = globalThis.ResizeObserver;
  const savedElement = globalThis.Element;
  const savedHTMLElement = globalThis.HTMLElement;
  const savedNode = globalThis.Node;
  const savedGetComputedStyle = globalThis.getComputedStyle;
  const savedAct = (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT;

  let observerInstances = 0;
  let offsetParentReads = 0;

  class CountingResizeObserver {
    constructor() {
      observerInstances += 1;
    }
    observe() {}
    unobserve() {}
    disconnect() {}
  }

  (globalThis as unknown as { window: Window }).window = win;
  (globalThis as unknown as { document: Document }).document = win.document;
  (globalThis as unknown as { ResizeObserver: typeof ResizeObserver }).ResizeObserver =
    CountingResizeObserver as unknown as typeof ResizeObserver;
  (globalThis as unknown as { Element: typeof Element }).Element = win.Element;
  (globalThis as unknown as { HTMLElement: typeof HTMLElement }).HTMLElement = win.HTMLElement;
  (globalThis as unknown as { Node: typeof Node }).Node = win.Node;
  (globalThis as unknown as { getComputedStyle: typeof getComputedStyle }).getComputedStyle =
    win.getComputedStyle.bind(win);
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

  const layer = win.document.getElementById("layer") as HTMLElement;
  const scroller = win.document.getElementById("scroller") as HTMLElement;
  const rail = win.document.getElementById("rail") as HTMLElement;
  const origOffsetParent = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "offsetParent");
  Object.defineProperty(win.HTMLElement.prototype, "offsetParent", {
    configurable: true,
    get() {
      if ((this as HTMLElement).classList?.contains("acpmux-minimap__card")) offsetParentReads += 1;
      return layer;
    },
  });

  const root = createRoot(rail);
  try {
    await act(async () => {
      root.render(
        <PreviewCard
          id="card-1"
          x={52}
          center={180}
          viewportHeight={600}
          scroller={scroller}
          prompt="First prompt"
          row={0}
          reply={[{ kind: "paragraph", spans: [{ text: "Short reply preview", bold: false }] }]}
          metadata={{ at: 1_700_000_040_000, links: [] }}
          onPointerLeave={() => {}}
        />,
      );
    });

    // Only 1 ResizeObserver instance (down from 2) and 1 offsetParent read (down from 2).
    expect(observerInstances).toBe(1);
    expect(offsetParentReads).toBe(1);

    // Sweeping across 20 rows reuses the cached origin and creates 0 additional observers or offsetParent reads.
    for (let r = 1; r <= 20; r += 1) {
      await act(async () => {
        root.render(
          <PreviewCard
            id="card-1"
            x={52}
            center={180 + r * 12}
            viewportHeight={600}
            scroller={scroller}
            prompt={`Prompt ${r}`}
            row={r}
            reply={[{ kind: "paragraph", spans: [{ text: `Short reply ${r}`, bold: false }] }]}
            metadata={{ at: 1_700_000_040_000 + r * 1000, links: [] }}
            onPointerLeave={() => {}}
          />,
        );
      });
    }
    expect(observerInstances).toBe(1);
    expect(offsetParentReads).toBe(1);
  } finally {
    await act(async () => root.unmount());
    if (origOffsetParent) Object.defineProperty(win.HTMLElement.prototype, "offsetParent", origOffsetParent);
    (globalThis as unknown as { window: Window }).window = savedWindow;
    (globalThis as unknown as { document: Document }).document = savedDocument;
    (globalThis as unknown as { ResizeObserver: typeof ResizeObserver }).ResizeObserver = savedResizeObserver;
    (globalThis as unknown as { Element: typeof Element }).Element = savedElement;
    (globalThis as unknown as { HTMLElement: typeof HTMLElement }).HTMLElement = savedHTMLElement;
    (globalThis as unknown as { Node: typeof Node }).Node = savedNode;
    (globalThis as unknown as { getComputedStyle: typeof getComputedStyle }).getComputedStyle = savedGetComputedStyle;
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = savedAct;
    dom.window.close();
  }
});

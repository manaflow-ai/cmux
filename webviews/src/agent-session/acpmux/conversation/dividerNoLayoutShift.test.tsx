// l10n-allow-file: fixture text for zero-layout-shift divider tests, not shipped UI.
// Neither DateLine ("Today 7:02 PM") nor SinceDivider ("new line") shifts transcript rows when
// inserted, moved, or removed — individually or together — in model layout, useChatVirtualizer,
// TanStackTranscript, or ReservePlanner.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, useRef, type Ref } from "react";
import type { Root } from "react-dom/client";
import {
  type AcpmuxRow,
  SINCE_DIVIDER,
  isBeforeFooter,
  isContinuationFooter,
  isLastFooter,
  keepsReplyRoom,
  layoutConversation,
  nextDrawnRow,
  prevDrawnRow,
  statusEdge,
} from "../model";
import { DATE } from "./turns";
import { useChatVirtualizer, type ChatVirtualizerHandle } from "../../../ui/useChatVirtualizer";
import { ReservePlanner } from "../list/reservePlanner";
import { teardownDom } from "../../../../test/support/domTeardown";

const WIDTH = 680;
const BASE_AT = Date.UTC(2026, 11, 11, 19, 0, 0);

const makeRow = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: BASE_AT,
  ...extra,
});

const dateRow = (id = "date-u2", at = BASE_AT + 2 * 36e5): AcpmuxRow => makeRow(id, DATE, { at });
const sinceRow = (seq = 41): AcpmuxRow =>
  makeRow(SINCE_DIVIDER, SINCE_DIVIDER, {
    at: BASE_AT + 10_000,
    since: { key: `s:${seq}`, seq, turns: 1 },
  });

const twoTurns = (): AcpmuxRow[] => [
  makeRow("u1", "user", { text: "First prompt", at: BASE_AT }),
  makeRow("a1", "assistant", { text: "First answer with enough text to measure.", at: BASE_AT + 2_000 }),
  makeRow("f1", "turnSummary", { status: "completed", text: "12s", durationMs: 12_000, at: BASE_AT + 3_000 }),
  makeRow("u2", "user", { text: "Second prompt after an hour", at: BASE_AT + 2 * 36e5 }),
  makeRow("a2", "assistant", { text: "Second answer.", at: BASE_AT + 2 * 36e5 + 2_000 }),
  makeRow("f2", "turnSummary", { status: "completed", text: "8s", durationMs: 8_000, at: BASE_AT + 2 * 36e5 + 3_000 }),
];

const topsById = (rows: readonly AcpmuxRow[]) => {
  const layout = layoutConversation(rows, WIDTH);
  const tops = new Map<string, { top: number; height: number; gap: number }>();
  for (let i = 0; i < rows.length; i += 1) {
    tops.set(rows[i]!.id, { top: layout.tops[i]!, height: layout.heights[i]!, gap: layout.gaps?.[i] ?? 0 });
  }
  return { layout, tops };
};

describe("model layout: DateLine and SinceDivider take zero height and shift nothing", () => {
  test("inserting DATE at index 0 (first turn >1h) moves no row and changes no totalHeight", () => {
    const plain = twoTurns();
    const withTopDate = [dateRow("date-u1", BASE_AT), ...plain];
    const base = topsById(plain);
    const next = topsById(withTopDate);
    expect(next.tops.get("date-u1")?.height).toBe(0);
    expect(next.tops.get("date-u1")?.gap).toBe(0);
    expect(next.layout.totalHeight).toBe(base.layout.totalHeight);
    for (const row of plain) {
      expect(next.tops.get(row.id)).toEqual(base.tops.get(row.id));
    }
  });

  test("inserting DATE between turns moves no row and changes no totalHeight", () => {
    const plain = twoTurns();
    const withMidDate = [...plain.slice(0, 3), dateRow("date-u2"), ...plain.slice(3)];
    const base = topsById(plain);
    const next = topsById(withMidDate);
    expect(next.tops.get("date-u2")?.height).toBe(0);
    expect(next.tops.get("date-u2")?.gap).toBe(0);
    expect(next.layout.totalHeight).toBe(base.layout.totalHeight);
    for (const row of plain) {
      expect(next.tops.get(row.id)).toEqual(base.tops.get(row.id));
    }
  });

  test("inserting SINCE_DIVIDER and DATE together at the same turn boundary moves no row", () => {
    const plain = twoTurns();
    const withBoth = [...plain.slice(0, 3), sinceRow(), dateRow("date-u2"), ...plain.slice(3)];
    const base = topsById(plain);
    const next = topsById(withBoth);
    expect(next.tops.get(SINCE_DIVIDER)?.height).toBe(0);
    expect(next.tops.get("date-u2")?.height).toBe(0);
    expect(next.layout.totalHeight).toBe(base.layout.totalHeight);
    for (const row of plain) {
      expect(next.tops.get(row.id)).toEqual(base.tops.get(row.id));
    }
  });

  test("nextDrawnRow and prevDrawnRow skip DATE and recap-less SINCE_DIVIDER so neighbouring row edges never flip", () => {
    const reply = makeRow("a1", "assistant", { text: "Answer" });
    const footer = makeRow("f1", "turnSummary", { status: "completed", text: "5s" });
    const worked = makeRow("w2", "worked", { text: "Worked for 5s" });
    const plain = [reply, footer, worked];
    const withDividers = [reply, sinceRow(10), footer, sinceRow(11), dateRow("date-w2"), worked];

    // Reply -> footer edge stays identical across an intervening zero-height divider.
    expect(nextDrawnRow(withDividers, 0)).toBe(footer);
    expect(isBeforeFooter(reply, nextDrawnRow(withDividers, 0))).toBe(isBeforeFooter(reply, nextDrawnRow(plain, 0)));
    expect(keepsReplyRoom(reply, nextDrawnRow(withDividers, 0))).toBe(keepsReplyRoom(reply, nextDrawnRow(plain, 0)));

    // Footer -> worked edge stays identical across intervening SINCE_DIVIDER + DATE.
    expect(nextDrawnRow(withDividers, 2)).toBe(worked);
    expect(isLastFooter(footer, nextDrawnRow(withDividers, 2))).toBe(isLastFooter(footer, nextDrawnRow(plain, 1)));
    expect(isContinuationFooter(footer, nextDrawnRow(withDividers, 2))).toBe(
      isContinuationFooter(footer, nextDrawnRow(plain, 1)),
    );
    expect(prevDrawnRow(withDividers, 5)).toBe(footer);
    expect(statusEdge(footer, nextDrawnRow(withDividers, 2), prevDrawnRow(withDividers, 2))).toBe(
      statusEdge(footer, nextDrawnRow(plain, 1), prevDrawnRow(plain, 1)),
    );

    // A SINCE_DIVIDER with a recap IS drawn content and is not skipped.
    const withRecap = makeRow(SINCE_DIVIDER, SINCE_DIVIDER, {
      since: { key: "s:99", seq: 99, turns: 1, recap: { key: "r:1", text: "• Fixed the parser." } },
    });
    expect(nextDrawnRow([footer, withRecap, worked], 0)).toBe(withRecap);
  });

  test("layoutConversation preserves known remembered heights across inserted DATE and recap-less SINCE_DIVIDER", () => {
    const u1 = makeRow("u1", "user", { text: "Hello", at: BASE_AT });
    const a1 = makeRow("a1", "assistant", { text: "Answer.", at: BASE_AT + 1_000 });
    const f1 = makeRow("f1", "turnSummary", {
      status: "completed",
      text: "5s",
      durationMs: 5_000,
      at: BASE_AT + 2_000,
    });
    const w2 = makeRow("w2", "worked", { text: "Worked for 5s", at: BASE_AT + 2 * 36e5 });
    const plain = [u1, a1, f1, w2];
    const known = new WeakMap<AcpmuxRow, never>();

    // Record a real measured height on f1 that differs from its default estimate (50 vs 32).
    const base = layoutConversation(plain, WIDTH, undefined, (row) => (row === f1 ? 50 : undefined), known);
    expect(base.heights[2]).toBe(50);

    // Inserting DATE and recap-less SINCE_DIVIDER between f1 and w2 must keep f1's edge key stable so
    // layoutConversation reuses its remembered height instead of snapping back to the estimate.
    const withDividers = [u1, a1, f1, sinceRow(42), dateRow("date-w2"), w2];
    const next = layoutConversation(withDividers, WIDTH, undefined, undefined, known);
    expect(next.heights[2]).toBe(50);
    expect(next.totalHeight).toBe(base.totalHeight);
    expect(next.tops[5]).toBe(base.tops[3]);

    // Incremental layout with previous must also match exactly.
    const inc = layoutConversation(withDividers, WIDTH, undefined, undefined, known, { rows: plain, layout: base });
    expect(inc.heights[2]).toBe(50);
    expect(inc.totalHeight).toBe(base.totalHeight);
    expect(inc.tops[5]).toBe(base.tops[3]);
  });
});

describe("useChatVirtualizer: gap sync prevents double-gap or collapse when dividers insert, move, or leave", () => {
  const scope = globalThis as Record<string, unknown>;
  const keys = [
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
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  let dom: JSDOM;
  let root: Root | undefined;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      IS_REACT_ACT_ENVIRONMENT: true,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      Node: dom.window.Node,
      Event: dom.window.Event,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
      cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    });
  });

  afterAll(async () => {
    act(() => root?.unmount());
    root = undefined;
    await teardownDom(saved, { window: dom.window });
  });

  type Item = { id: string; body: number; gapBelow: number };
  type Probe = { handle: ChatVirtualizerHandle; nodes: Map<string, HTMLElement> };

  function Harness({
    items,
    token,
    version,
    probe,
  }: {
    items: readonly Item[];
    token: object;
    version: number;
    probe: Ref<Probe>;
  }) {
    const scroller = useRef<HTMLDivElement>(null);
    const nodes = useRef(new Map<string, HTMLElement>());
    const handle = useChatVirtualizer({
      count: items.length,
      getScrollElement: () => scroller.current,
      estimateSize: (index) => items[index]!.body,
      getItemKey: (index) => items[index]!.id,
      itemKeyVersion: version,
      getItemGap: (index) => items[index]!.gapBelow,
      itemGapToken: token,
      measureElement: (element) => items[Number(element.getAttribute("data-index"))]!.body,
      followOnAppend: false,
      scrollEndThreshold: -1,
      overscan: 4,
      paddingStart: 0,
      paddingEnd: 0,
      initialRect: { width: 600, height: 400 },
    });
    useImperativeHandle(probe, () => ({ handle, nodes: nodes.current }));
    return (
      <div ref={scroller} style={{ height: 400, overflow: "auto" }}>
        {items.map((item, index) => (
          <article
            key={item.id}
            data-index={index}
            ref={(node) => {
              if (node) nodes.current.set(item.id, node);
              else nodes.current.delete(item.id);
            }}
          />
        ))}
      </div>
    );
  }

  test("inserting, moving, and removing zero-height dividers keeps measured rows at identical pixels", async () => {
    const { createRoot } = await import("react-dom/client");
    const probe: { current: Probe | null } = { current: null };
    root = createRoot(document.getElementById("root")!);

    // Initial state: 3 turns separated by 32px turn gaps, measured with real DOM heights.
    const plain: Item[] = [
      { id: "r0", body: 84, gapBelow: 32 },
      { id: "r1", body: 112, gapBelow: 32 },
      { id: "r2", body: 76, gapBelow: 0 },
    ];
    act(() => root!.render(<Harness items={plain} token={{}} version={1} probe={probe} />));
    // Simulate ResizeObserver measuring every mounted row into itemSizeCache.
    act(() => {
      for (const node of probe.current!.nodes.values()) probe.current!.handle.api.measureElement(node);
    });

    const startOf = (id: string) => probe.current!.handle.api.getMeasurements().find((item) => item.key === id)?.start;
    const baseStarts = { r0: startOf("r0"), r1: startOf("r1"), r2: startOf("r2") };
    const baseTotal = probe.current!.handle.api.getTotalSize();
    expect(baseStarts).toEqual({ r0: 0, r1: 116, r2: 260 });
    expect(baseTotal).toBe(336);

    // 1. Insert SINCE_DIVIDER + DATE between r0 and r1 (r0's gapBelow drops 32 -> 0, date carries 32).
    const withBoth: Item[] = [
      { id: "r0", body: 84, gapBelow: 0 },
      { id: SINCE_DIVIDER, body: 0, gapBelow: 0 },
      { id: "date-r1", body: 0, gapBelow: 32 },
      { id: "r1", body: 112, gapBelow: 32 },
      { id: "r2", body: 76, gapBelow: 0 },
    ];
    act(() => root!.render(<Harness items={withBoth} token={{}} version={2} probe={probe} />));
    expect({ r0: startOf("r0"), r1: startOf("r1"), r2: startOf("r2") }).toEqual(baseStarts);
    expect(probe.current!.handle.api.getTotalSize()).toBe(baseTotal);

    // Measure the newly mounted divider nodes too, then move SINCE_DIVIDER to between r1 and r2.
    act(() => {
      for (const node of probe.current!.nodes.values()) probe.current!.handle.api.measureElement(node);
    });
    const movedSince: Item[] = [
      { id: "r0", body: 84, gapBelow: 0 },
      { id: "date-r1", body: 0, gapBelow: 32 },
      { id: "r1", body: 112, gapBelow: 0 },
      { id: SINCE_DIVIDER, body: 0, gapBelow: 32 },
      { id: "r2", body: 76, gapBelow: 0 },
    ];
    act(() => root!.render(<Harness items={movedSince} token={{}} version={3} probe={probe} />));
    expect({ r0: startOf("r0"), r1: startOf("r1"), r2: startOf("r2") }).toEqual(baseStarts);
    expect(probe.current!.handle.api.getTotalSize()).toBe(baseTotal);

    // 3. Remove both dividers: r0 and r1 regain gapBelow=32 synchronously with 0px shift (no collapse).
    act(() => root!.render(<Harness items={plain} token={{}} version={4} probe={probe} />));
    expect({ r0: startOf("r0"), r1: startOf("r1"), r2: startOf("r2") }).toEqual(baseStarts);
    expect(probe.current!.handle.api.getTotalSize()).toBe(baseTotal);
  });

  test("inserting and removing DATE above a scrolled viewport syncs gaps before setOptions (single render, zero scroll jump)", async () => {
    const { createRoot } = await import("react-dom/client");
    const base: Item[] = Array.from({ length: 10 }, (_, index) => ({
      id: `r${index}`,
      body: 100,
      gapBelow: index === 1 ? 32 : 8,
    }));
    const snapshots: Array<{ r5Start: number; totalSize: number; scrollTop: number }> = [];
    let scrollerNode: HTMLDivElement | null = null;
    let handle!: ChatVirtualizerHandle;
    const nodes = new Map<string, HTMLElement>();

    function ScrolledHarness({ items, token }: { items: readonly Item[]; token: number }) {
      const scrollerRef = useRef<HTMLDivElement>(null);
      const virtualizer = useChatVirtualizer({
        count: items.length,
        getScrollElement: () => scrollerRef.current,
        estimateSize: (index) => items[index]!.body,
        getItemKey: (index) => items[index]!.id,
        getItemGap: (index) => items[index]!.gapBelow,
        itemGapToken: token,
        // Drawn height differs from estimate so itemSizeCache holds real measured entries.
        measureElement: (el) => items[Number(el.getAttribute("data-index"))]!.body + 10,
        followOnAppend: false,
        scrollEndThreshold: -1,
        overscan: 5,
        paddingStart: 32,
        paddingEnd: 16,
        initialRect: { width: WIDTH, height: 300 },
      });
      handle = virtualizer;
      const r5Index = items.findIndex((item) => item.id === "r5");
      if (r5Index >= 0 && virtualizer.measurementsCache[r5Index]) {
        snapshots.push({
          r5Start: virtualizer.measurementsCache[r5Index]!.start,
          totalSize: virtualizer.totalSize,
          scrollTop: scrollerRef.current?.scrollTop ?? 0,
        });
      }
      return (
        <div
          ref={(el) => {
            scrollerRef.current = el;
            scrollerNode = el;
          }}
          style={{ height: 300, overflow: "auto" }}
        >
          {items.map((item, index) => (
            <div
              key={item.id}
              data-index={index}
              ref={(el) => {
                if (el) nodes.set(item.id, el);
                else nodes.delete(item.id);
              }}
            />
          ))}
        </div>
      );
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const localRoot = createRoot(host);
    try {
      act(() => localRoot.render(<ScrolledHarness items={base} token={1} />));
      act(() => {
        for (const node of nodes.values()) handle.api.measureElement(node);
        Object.defineProperty(scrollerNode!, "clientHeight", { configurable: true, value: 300 });
        Object.defineProperty(scrollerNode!, "scrollHeight", { configurable: true, get: () => handle.totalSize });
        scrollerNode!.scrollTop = 500;
        handle.api.syncOffset(500);
      });

      const baselineStart = handle.measurementsCache[5]!.start;
      const baselineTotal = handle.totalSize;
      const baselineScreenY = baselineStart - scrollerNode!.scrollTop;

      // Insert DATE between r1 and r2 (above the scrolled viewport): r1 gap moves 32 -> 0, DATE carries 32.
      snapshots.length = 0;
      const withDate: Item[] = [
        base[0]!,
        { ...base[1]!, gapBelow: 0 },
        { id: "date-r2", body: 0, gapBelow: 32 },
        ...base.slice(2),
      ];
      act(() => localRoot.render(<ScrolledHarness items={withDate} token={2} />));

      // Single render pass with zero intermediate double-gap and zero scrollTop jump.
      expect(snapshots).toHaveLength(1);
      expect(snapshots[0]).toEqual({ r5Start: baselineStart, totalSize: baselineTotal, scrollTop: 500 });
      expect(scrollerNode!.scrollTop).toBe(500);
      expect(handle.measurementsCache[6]!.start - scrollerNode!.scrollTop).toBe(baselineScreenY);

      // In-place gap swap via itemGapToken alone (same count and edge keys): updates on render 1.
      snapshots.length = 0;
      const swapped: Item[] = [
        base[0]!,
        { ...base[1]!, gapBelow: 16 },
        { id: "date-r2", body: 0, gapBelow: 16 },
        ...base.slice(2),
      ];
      act(() => localRoot.render(<ScrolledHarness items={swapped} token={3} />));
      expect(snapshots).toHaveLength(1);
      expect(snapshots[0]).toEqual({ r5Start: baselineStart, totalSize: baselineTotal, scrollTop: 500 });

      // Remove DATE above the scrolled viewport: single render pass, zero collapsed-gap jump.
      snapshots.length = 0;
      act(() => localRoot.render(<ScrolledHarness items={base} token={4} />));
      expect(snapshots).toHaveLength(1);
      expect(snapshots[0]).toEqual({ r5Start: baselineStart, totalSize: baselineTotal, scrollTop: 500 });
      expect(scrollerNode!.scrollTop).toBe(500);
      expect(handle.measurementsCache[5]!.start - scrollerNode!.scrollTop).toBe(baselineScreenY);
    } finally {
      act(() => localRoot.unmount());
      host.remove();
    }
  });
});

describe("ReservePlanner: measured body heights stay decoupled from inter-row gaps", () => {
  test("inserting and removing a zero-height divider above the pin keeps reserve height steady", () => {
    const planner = new ReservePlanner();
    const rowsPlain = twoTurns();
    const estPlain = layoutConversation(rowsPlain, WIDTH);
    const rowIndexOf = (rows: readonly AcpmuxRow[], id: string) => {
      const idx = rows.findIndex((r) => r.id === id);
      return idx >= 0 ? idx : undefined;
    };

    const plan1 = planner.plan({
      sessionId: "s1",
      rows: rowsPlain,
      firstGap: 0,
      estimateHeights: estPlain.heights,
      estimateGaps: estPlain.gaps ?? new Float64Array(0),
      estimateTotalHeight: estPlain.totalHeight,
      contentStart: 16,
      baseBottomPadding: 100,
      footRoom: 0,
      boxHeight: 600,
      rowWidth: WIDTH,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 20,
      promptCount: 22,
      openAt: null,
      pendingScroll: false,
      rowIndexOf,
    });
    // Commit a measured height taller than estimate on row 0 (u1) with its gapBelow baked in.
    const u1Gap = estPlain.gaps?.[1] ?? 0;
    const u1RealBody = estPlain.heights[0]! + 40;
    planner.commit(
      plan1,
      [{ index: 0, key: "s1:u1", start: 16, size: u1RealBody + u1Gap, end: 16 + u1RealBody + u1Gap, lane: 0 }],
      rowsPlain,
      estPlain.heights,
      estPlain.gaps ?? new Float64Array(0),
      WIDTH,
    );

    // Insert DATE at index 0 and SINCE_DIVIDER after f1: bareContent must stay identical.
    const rowsWithDividers = [dateRow("date-u1", BASE_AT), ...rowsPlain.slice(0, 3), sinceRow(), ...rowsPlain.slice(3)];
    const estWith = layoutConversation(rowsWithDividers, WIDTH);
    const plan2 = planner.plan({
      sessionId: "s1",
      rows: rowsWithDividers,
      firstGap: 0,
      estimateHeights: estWith.heights,
      estimateGaps: estWith.gaps ?? new Float64Array(0),
      estimateTotalHeight: estWith.totalHeight,
      contentStart: 16,
      baseBottomPadding: 100,
      footRoom: 0,
      boxHeight: 600,
      rowWidth: WIDTH,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 20,
      promptCount: 22,
      openAt: null,
      pendingScroll: false,
      rowIndexOf,
    });

    // Re-plan without dividers after measuring: bareContent matches with and without dividers.
    const plan3 = planner.plan({
      sessionId: "s1",
      rows: rowsPlain,
      firstGap: 0,
      estimateHeights: estPlain.heights,
      estimateGaps: estPlain.gaps ?? new Float64Array(0),
      estimateTotalHeight: estPlain.totalHeight,
      contentStart: 16,
      baseBottomPadding: 100,
      footRoom: 0,
      boxHeight: 600,
      rowWidth: WIDTH,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 20,
      promptCount: 22,
      openAt: null,
      pendingScroll: false,
      rowIndexOf,
    });
    expect(plan2.bareContent).toBe(plan3.bareContent);
  });
});

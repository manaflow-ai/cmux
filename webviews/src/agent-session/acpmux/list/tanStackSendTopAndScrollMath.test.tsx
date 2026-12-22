// l10n-allow-file: test fixture prompts and replies, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import type { VirtualItem } from "@tanstack/react-virtual";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../model";
import { LIVE_THINKING, THINKING } from "../conversation/turns";
import { stackRoomFor, type StackParts, type StackPass } from "./listStackRoom";
import { Window } from "happy-dom";

function setupDom() {
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
  const win = new Window({ url: "http://localhost/" });
  const roCallbacks: { cb: ResizeObserverCallback; targets: Set<Element> }[] = [];
  class MockResizeObserver {
    private readonly entry: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.entry = { cb, targets: new Set() };
      roCallbacks.push(this.entry);
    }
    observe(target: Element) {
      this.entry.targets.add(target);
    }
    unobserve(target: Element) {
      this.entry.targets.delete(target);
    }
    disconnect() {
      this.entry.targets.clear();
    }
  }
  const flushRO = () => {
    for (const { cb, targets } of roCallbacks) {
      const entries = [...targets].map((target) => {
        const el = target as HTMLElement;
        const width = el.clientWidth || 0;
        const height = el.clientHeight || 0;
        return {
          target,
          contentRect: { width, height, top: 0, left: 0, right: width, bottom: height, x: 0, y: 0, toJSON() {} },
          borderBoxSize: [{ inlineSize: width, blockSize: height }],
          contentBoxSize: [{ inlineSize: width, blockSize: height }],
        } as unknown as ResizeObserverEntry;
      });
      if (entries.length > 0) cb(entries, {} as ResizeObserver);
    }
  };
  const prev = new Map<string, PropertyDescriptor | undefined>();
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLDivElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "WheelEvent",
    "MouseEvent",
    "PointerEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "localStorage",
  ];
  for (const key of keys) {
    prev.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    const value =
      key === "requestAnimationFrame"
        ? (cb: FrameRequestCallback) => setTimeout(() => cb(performance.now()), 0)
        : key === "cancelAnimationFrame"
          ? (id: number) => clearTimeout(id)
          : key === "ResizeObserver"
            ? MockResizeObserver
            : (win as unknown as Record<string, unknown>)[key];
    Object.defineProperty(globalThis, key, { configurable: true, writable: true, value });
  }
  const cleanup = () => {
    if (prevAct) Object.defineProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT", prevAct);
    else delete (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT;
    for (const [key, desc] of prev) {
      if (desc) Object.defineProperty(globalThis, key, desc);
      else delete (globalThis as Record<string, unknown>)[key];
    }
    win.close();
  };
  return { cleanup, flushRO };
}

const emptyFolds = new Set<string>();
const noop = () => {};
const mockReferences = () =>
  ({
    cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
    scopeOf: () => undefined,
  }) as never;
const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function makeVirtualItems(heights: number[], paddingStart: number, gap = 8): VirtualItem[] {
  const out: VirtualItem[] = [];
  let cursor = paddingStart;
  for (let i = 0; i < heights.length; i += 1) {
    const size = heights[i]!;
    out.push({
      key: `k-${i}`,
      index: i,
      start: cursor,
      end: cursor + size,
      size,
      lane: 0,
    });
    cursor += size + gap;
  }
  return out;
}

describe("computeSendTopPlan mathematical invariants", () => {
  test("honors prevState.released: freezes room while scrolled up even as the last turn streams or expands", async () => {
    const { cleanup, flushRO } = setupDom();
    void flushRO;
    cleanups.push(cleanup);
    const { computeSendTopPlan } = await import("./TanStackTranscript");
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1000, kind: "user", text: "Turn 1" },
      { id: "a1", version: 1, at: 1100, kind: "assistant", text: "Answer 1" },
      { id: "local-p2", promptId: "p2", version: 1, at: 2000, kind: "user", text: "Turn 2", pending: true },
      { id: "a2", version: 1, at: 2100, kind: "assistant", text: "Streaming..." },
    ];
    const sentPromptIds = new Set(["local-p2", "p2"]);
    const baseMeasurements = makeVirtualItems([48, 200, 48, 40], 20);

    const initial = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-1",
      rows,
      sentPromptIds,
      measurements: baseMeasurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s-1", promptId: undefined, room: 0 },
    });
    expect(initial.room).toBeGreaterThan(300);
    expect(initial.released).toBeUndefined();

    // Reader scrolls up (`released: true`): streaming grows row `a2` by +250px -> room MUST stay frozen.
    const grownMeasurements = makeVirtualItems([48, 200, 48, 290], 20);
    const frozen = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-1",
      rows,
      sentPromptIds,
      measurements: grownMeasurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s-1", promptId: initial.promptId, room: initial.room, released: true },
    });
    expect(frozen.room).toBe(initial.room);
    expect(frozen.released).toBe(true);

    // Canonical swap (`local-p2` -> `user-42` carrying `promptId: "p2"`) while still scrolled up:
    // room stays frozen AND promptId advances cleanly to canonical id.
    const canonicalRows: AcpmuxRow[] = [
      rows[0]!,
      rows[1]!,
      { id: "user-42", promptId: "p2", version: 2, at: 2000, kind: "user", text: "Turn 2" },
      rows[3]!,
    ];
    const frozenAfterCanonical = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-1",
      rows: canonicalRows,
      sentPromptIds,
      measurements: grownMeasurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s-1", promptId: "local-p2", room: initial.room, released: true },
    });
    expect(frozenAfterCanonical.room).toBe(initial.room);
    expect(frozenAfterCanonical.promptId).toBe("user-42");
    expect(frozenAfterCanonical.released).toBe(true);

    // Reader re-engages following (`released` cleared): room immediately recalculates to reflect grown turn.
    const resumed = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-1",
      rows: canonicalRows,
      sentPromptIds,
      measurements: grownMeasurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s-1", promptId: "user-42", room: initial.room },
    });
    expect(resumed.room).toBe(initial.room - 250);
    expect(resumed.released).toBeUndefined();
  });

  test("subtracts origin in peek threshold and is strictly origin-invariant (zero footRoom oscillation)", async () => {
    const { cleanup, flushRO } = setupDom();
    void flushRO;
    cleanups.push(cleanup);
    const { computeSendTopPlan } = await import("./TanStackTranscript");
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1000, kind: "user", text: "Tiny" },
      { id: "local-p2", promptId: "p2", version: 1, at: 2000, kind: "user", text: "Second", pending: true },
      { id: "a2", version: 1, at: 2100, kind: "assistant", text: "Reply" },
    ];
    const sentPromptIds = new Set(["local-p2", "p2"]);

    // Case A: Only 48px above `local-p2` (<= SCROLL_PREVIOUS_ITEM_PEEK * 2 = 112), with large `origin = 400`.
    const shortAboveWithOrigin = makeVirtualItems([40, 48, 40], 20 + 400);
    const shortPlan = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-2",
      rows,
      sentPromptIds,
      measurements: shortAboveWithOrigin,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 400,
      baseBottomPadding: 100,
      prevState: { session: "s-2", promptId: undefined, room: 0 },
    });
    expect(shortPlan.room).toBe(0);

    // Case B: Enough content above `local-p2` (200px > 112). Identical with origin=350 and origin=0.
    const tallAboveWithOrigin = makeVirtualItems([200, 48, 40], 20 + 350);
    const tallAboveZeroOrigin = makeVirtualItems([200, 48, 40], 20);
    const withOrigin = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-3",
      rows,
      sentPromptIds,
      measurements: tallAboveWithOrigin,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 350,
      baseBottomPadding: 100,
      prevState: { session: "s-3", promptId: undefined, room: 0 },
    });
    const zeroOrigin = computeSendTopPlan({
      sendTop: true,
      sessionId: "s-3",
      rows,
      sentPromptIds,
      measurements: tallAboveZeroOrigin,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 20,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s-3", promptId: withOrigin.promptId, room: withOrigin.room },
    });
    expect(withOrigin.room).toBeGreaterThan(0);
    expect(zeroOrigin.room).toBe(withOrigin.room);
  });

  test("listStackRoom: composer collapse + shorter prompt is path-independent and never drops rows", () => {
    const parts = (space: number, card: number): StackParts => ({ space, card, tray: 0, notice: 0, copy: 0 });
    const pass = (over: Partial<StackPass> = {}): StackPass => ({
      follows: true,
      running: true,
      lineLast: false,
      rowsGrew: 0,
      restExtra: 56,
      sends: 1,
      now: 150,
      ...over,
    });
    const idleTall = stackRoomFor(undefined, parts(148, 148), pass({ sends: 0, now: 0 }));
    const sentFrame = stackRoomFor(idleTall, parts(148, 148), pass({ sends: 1, now: 100 }));

    // Path 1: composer collapses by 60px in frame 1, then 36px prompt arrives in frame 2.
    const f1 = stackRoomFor(sentFrame, parts(88, 88), pass({ rowsGrew: 0 }));
    const f2 = stackRoomFor(f1, parts(88, 88), pass({ rowsGrew: 36, promptCame: true }));

    // Path 2: composer collapses by 60px AND 36px prompt arrives in the same frame.
    const single = stackRoomFor(sentFrame, parts(88, 88), pass({ rowsGrew: 36, promptCame: true }));

    expect(f2.cleared).toBe(24);
    expect(single.cleared).toBe(24);
    expect(f2.reach).toBe(single.reach);
    const settled = stackRoomFor(f2, parts(88, 88), pass({ rowsGrew: 24 }));
    expect(settled.cleared).toBe(0);
  });
});

describe("TanStackTranscript first-send adoption and scroll math DOM invariants", () => {
  test("first send transitioning sessionId undefined -> newId in one batch never flashes data-pending-scroll and keeps data-send-thinking", async () => {
    const { cleanup, flushRO } = setupDom();
    void flushRO;
    cleanups.push(cleanup);
    const { TanStackTranscript } = await import("./TanStackTranscript");

    const Row = Object.assign(
      ({ row }: { row: AcpmuxRow }) => <div data-test-row={row.id}>{row.text ?? row.kind}</div>,
      { measure: () => 48 },
    );
    const registry = { user: Row, assistant: Row, working: Row, worked: Row, activity: Row, thinking: Row } as never;

    const host = document.createElement("div");
    host.style.height = "600px";
    host.style.width = "700px";
    document.body.appendChild(host);
    const root = createRoot(host);
    const references = mockReferences();

    let sawPendingScrollOnAdoption = false;
    const mo = new MutationObserver(() => {
      const scroller = host.querySelector<HTMLElement>(".acpmux-scroll");
      if (scroller?.hasAttribute("data-pending-scroll")) {
        sawPendingScrollOnAdoption = true;
      }
    });

    try {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={[]}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId={undefined}
            sends={0}
            working={false}
          />,
        );
      });
      mo.observe(host, { attributes: true, subtree: true, attributeFilter: ["data-pending-scroll"] });

      const firstRows: AcpmuxRow[] = [
        { id: "local-first", promptId: "first", version: 1, at: Date.now(), kind: "user", text: "Hi", pending: true },
        { id: LIVE_THINKING, version: 1, at: Date.now(), kind: THINKING, verbKey: "local-first", below: true },
      ];
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={firstRows}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId="ses-brand-new"
            sends={1}
            working={true}
          />,
        );
      });

      const scroller = host.querySelector<HTMLElement>(".acpmux-scroll");
      expect(scroller?.hasAttribute("data-pending-scroll")).toBe(false);
      expect(sawPendingScrollOnAdoption).toBe(false);

      const thinkingEl = host.querySelector<HTMLElement>(`[data-row-id="${LIVE_THINKING}"]`);
      expect(thinkingEl).not.toBeNull();
      expect(thinkingEl?.hasAttribute("data-send-thinking")).toBe(true);

      // Canonical ID swap (`local-first` -> `user-1` with `promptId: "first"`) keeps `data-send-thinking`
      const canonicalRows: AcpmuxRow[] = [
        { id: "user-1", promptId: "first", version: 2, at: Date.now(), kind: "user", text: "Hi" },
        { id: LIVE_THINKING, version: 2, at: Date.now(), kind: THINKING, verbKey: "user-1", below: true },
      ];
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={canonicalRows}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId="ses-brand-new"
            sends={1}
            working={true}
          />,
        );
      });
      const thinkingAfterCanonical = host.querySelector<HTMLElement>(`[data-row-id="${LIVE_THINKING}"]`);
      expect(thinkingAfterCanonical?.hasAttribute("data-send-thinking")).toBe(true);
    } finally {
      mo.disconnect();
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });

  test("switching from empty New Tab with prior pane sends to an existing chat clears sentPromptIds and positions cleanly", async () => {
    const { cleanup, flushRO } = setupDom();
    void flushRO;
    cleanups.push(cleanup);
    const { TanStackTranscript } = await import("./TanStackTranscript");

    const Row = Object.assign(
      ({ row }: { row: AcpmuxRow }) => <div data-test-row={row.id}>{row.text ?? row.kind}</div>,
      { measure: () => 48 },
    );
    const registry = { user: Row, assistant: Row, working: Row, worked: Row, activity: Row, thinking: Row } as never;

    const host = document.createElement("div");
    host.style.height = "600px";
    host.style.width = "700px";
    document.body.appendChild(host);
    const root = createRoot(host);
    const references = mockReferences();

    try {
      // Pane previously sent a message in another chat (`sends = 3`), now sits on empty New Tab (`sessionId = undefined`).
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={[]}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId={undefined}
            sends={3}
            working={false}
          />,
        );
      });

      // User opens an existing chat (`sends` stays 3): NOT a first-send adoption!
      const existingRows: AcpmuxRow[] = [
        { id: "u-old", version: 1, at: 1000, kind: "user", text: "Existing" },
        { id: LIVE_THINKING, version: 1, at: 1100, kind: THINKING, verbKey: "u-old", below: true },
      ];
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={existingRows}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId="ses-existing"
            sends={3}
            working={true}
          />,
        );
      });

      // Existing chat's thinking row must NOT falsely carry `data-send-thinking`.
      const thinkingEl = host.querySelector<HTMLElement>(`[data-row-id="${LIVE_THINKING}"]`);
      expect(thinkingEl?.hasAttribute("data-send-thinking")).toBe(false);
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });

  test("useTrackedGeometry clamps stale lastScrollTopRef when content shrinks so data-scrollable clears cleanly", async () => {
    const { cleanup, flushRO } = setupDom();
    void flushRO;
    cleanups.push(cleanup);
    const { TanStackTranscript } = await import("./TanStackTranscript");

    const Row = Object.assign(
      ({ row }: { row: AcpmuxRow }) => <div data-test-row={row.id}>{row.text ?? row.kind}</div>,
      { measure: () => 80 },
    );
    const registry = { user: Row, assistant: Row, working: Row, worked: Row, activity: Row, thinking: Row } as never;

    const host = document.createElement("div");
    host.style.height = "400px";
    host.style.width = "700px";
    document.body.appendChild(host);
    const root = createRoot(host);
    const references = mockReferences();

    const manyRows: AcpmuxRow[] = Array.from({ length: 16 }, (_, i) => ({
      id: `r-${i}`,
      version: 1,
      at: 1000 + i * 100,
      kind: i % 2 === 0 ? "user" : "assistant",
      text: `Message ${i}`,
    }));
    const fewRows: AcpmuxRow[] = manyRows.slice(0, 2);

    try {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={manyRows}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId="ses-shrink"
            sends={0}
            working={false}
          />,
        );
      });
      const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
      Object.defineProperties(scroller, {
        clientHeight: { configurable: true, get: () => 400 },
        clientWidth: { configurable: true, get: () => 700 },
        scrollHeight: {
          configurable: true,
          get: () => {
            const spacer = scroller.querySelector<HTMLElement>(".acpmux-spacer");
            return Math.max(400, parseFloat(spacer?.style.height || "0") || 0);
          },
        },
      });
      // Establish measured geometry (`boxMeasuredRef = true`, `boxHeightRef = 400`, `lastClientSizeRef.h = 400`)
      // and scroll to bottom (`lastScrollTopRef > 0`).
      await act(async () => {
        flushRO();
      });
      scroller.scrollTop = Math.max(0, scroller.scrollHeight - 400);
      await act(async () => {
        scroller.dispatchEvent(new Event("scroll"));
      });
      expect(scroller.dataset.scrollable).toBe("true");

      // Shrink list so content fits inside viewport (domMaxTop -> 0) WITHOUT firing a browser scroll event.
      // `syncScrollVisuals(false)` uses `useTrackedGeometry` and MUST clamp `lastScrollTopRef` to 0
      // so `data-scrollable` clears instead of staying stuck on stale `lastScrollTopRef > 1`.
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={fewRows}
            registry={registry}
            expanded={emptyFolds}
            onToggleActivity={noop}
            references={references}
            showMinimap={false}
            sessionId="ses-shrink"
            sends={0}
            working={false}
          />,
        );
      });
      expect(scroller.dataset.scrollable).toBeUndefined();
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });
});

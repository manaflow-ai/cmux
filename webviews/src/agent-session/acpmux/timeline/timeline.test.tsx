// Tests for the clean, pretext-free chat timeline primitives, data stores, spacing, and keyboard navigation.
import { describe, expect, test } from "bun:test";
import { QueryClient } from "@tanstack/react-query";
import type { AcpmuxRow } from "../model";
import { LiveTailStore } from "./liveTailStore";
import { buildPageIndex, chatHistoryQueryKey, commitSettledRowsToCache } from "./useChatHistory";
import { EMPTY_ROW_SELECTION, selectedRowsCopyText, stepRowSelection } from "./rowNavigation";
import { estimateRowHeight, isScrollAnchorRow, rowGapKind } from "./rowSpacing";
import { buildMinimapModel, buildMinimapSlots, jumpToVirtualTurn } from "./timelineMinimapHelpers";
import { createMockChatTransport, type RowPage } from "./transport";
import { createLocalAcpmuxTransport } from "./localAcpmuxTransport";

const row = (id: string, kind: AcpmuxRow["kind"], text = "", extra: Partial<AcpmuxRow> = {}): AcpmuxRow =>
  ({ id, kind, text, at: 1000, version: 1, ...extra }) as AcpmuxRow;

describe("LiveTailStore", () => {
  test("notifies only the mutated row on appendDelta and keeps order stable", () => {
    const store = new LiveTailStore();
    let orderHits = 0;
    let r1Hits = 0;
    let r2Hits = 0;
    store.subscribeOrder(() => {
      orderHits += 1;
    });
    store.subscribeRow("r1", () => {
      r1Hits += 1;
    });
    store.subscribeRow("r2", () => {
      r2Hits += 1;
    });

    store.upsertRow(row("r1", "assistant", "Hel", { streaming: true }), true);
    store.upsertRow(row("r2", "assistant", "Other", { streaming: true }), true);
    expect(orderHits).toBe(2);
    expect(r1Hits).toBe(1);
    expect(r2Hits).toBe(1);
    expect(store.getOrder()).toEqual(["r1", "r2"]);

    store.appendDelta("r1", "lo");
    expect(store.getRow("r1")?.text).toBe("Hello");
    expect(store.getRow("r1")?.version).toBe(2);
    expect(orderHits).toBe(2);
    expect(r1Hits).toBe(2);
    expect(r2Hits).toBe(1);

    store.commitSettled(["r1"]);
    expect(store.getOrder()).toEqual(["r2"]);
    expect(store.getRow("r1")).toBeUndefined();
    expect(orderHits).toBe(3);
    expect(r1Hits).toBe(3);
    expect(r2Hits).toBe(1);

    store.clear();
    expect(store.getOrder()).toEqual([]);
    expect(r2Hits).toBe(2);
  });
});

describe("useChatHistory page index & atomic commit", () => {
  test("indexes multi-page history in O(log P) and commits settled rows without duplicates", () => {
    const p0: RowPage = {
      rows: [row("u1", "user", "hi"), row("a1", "assistant", "hello")],
      hasBefore: false,
      hasAfter: true,
      cursorSeq: 10,
      edition: 1,
    };
    const p1: RowPage = {
      rows: [row("u2", "user", "next"), row("a2", "assistant", "streaming...")],
      hasBefore: true,
      hasAfter: false,
      beforeCursor: "p0",
      cursorSeq: 20,
      edition: 1,
    };
    const index = buildPageIndex([p0, p1]);
    expect(index.totalCount).toBe(4);
    expect(index.getAt(0)?.id).toBe("u1");
    expect(index.getAt(2)?.id).toBe("u2");
    expect(index.getAt(3)?.id).toBe("a2");
    expect(index.getAt(4)).toBeUndefined();
    expect(index.indexOf("u2")).toBe(2);
    expect(index.hasId("a1")).toBe(true);

    const qc = new QueryClient();
    const ref = { hostId: "local", sessionId: "s1" };
    qc.setQueryData(chatHistoryQueryKey(ref), { pages: [p0, p1], pageParams: [undefined, "p0"] });
    commitSettledRowsToCache(qc, ref, [
      row("a2", "assistant", "final answer", { version: 5 }),
      row("f2", "turnSummary", "final answer"),
    ]);
    const updated = qc.getQueryData<{ pages: RowPage[] }>(chatHistoryQueryKey(ref));
    expect(updated?.pages[1]!.rows.map((r) => `${r.id}:${r.text}`)).toEqual([
      "u2:next",
      "a2:final answer",
      "f2:final answer",
    ]);

    // When scrolled back into an evicted older window (`hasAfter: true`), live settled rows
    // must NOT be spliced onto the older slice.
    const oldRef = { hostId: "local", sessionId: "s-old-window" };
    qc.setQueryData(chatHistoryQueryKey(oldRef), { pages: [p0], pageParams: [{ direction: "before", cursor: "p0" }] });
    commitSettledRowsToCache(qc, oldRef, [row("a99", "assistant", "latest tail")]);
    const untouched = qc.getQueryData<{ pages: RowPage[] }>(chatHistoryQueryKey(oldRef));
    expect(untouched?.pages[0]!.rows.map((r) => r.id)).toEqual(["u1", "a1"]);
  });
});

describe("rowSpacing & rowNavigation", () => {
  test("maps turn, block, run, and footer gaps without pretext", () => {
    const prompt = row("u1", "user", "Fix the bug");
    const reply = row("a1", "assistant", "Done.");
    const footer = row("f1", "turnSummary", "Done.");
    const step = row("s1", "activity", "");
    expect(rowGapKind(reply, footer)).toBe("footer");
    expect(rowGapKind(footer, prompt)).toBe("turn");
    expect(rowGapKind(step, step)).toBe("none");
    expect(rowGapKind(step, reply)).toBe("run");
    expect(isScrollAnchorRow(prompt)).toBe(true);
    expect(isScrollAnchorRow(reply)).toBe(false);
    expect(estimateRowHeight(prompt)).toBeGreaterThan(40);
    expect(estimateRowHeight(reply)).toBeGreaterThan(25);
  });

  test("supports roving arrow navigation, shift-range extension, and plain-text copy", () => {
    const rows = [row("u1", "user", "First"), row("a1", "assistant", "Second"), row("u2", "user", "Third")];
    const step1 = stepRowSelection(EMPTY_ROW_SELECTION, rows, "home", false);
    expect(step1.next.activeId).toBe("u1");
    expect(step1.targetIndex).toBe(0);

    const step2 = stepRowSelection(step1.next, rows, "down", true);
    expect(step2.next.activeId).toBe("a1");
    expect([...step2.next.selectedIds]).toEqual(["u1", "a1"]);
    expect(selectedRowsCopyText(rows, step2.next.selectedIds)).toBe("First\n\nSecond");
  });
});

describe("ChatSessionTransport implementations", () => {
  test("MockChatTransport pages bidirectionally (beforeCursor and afterCursor)", async () => {
    const p0: RowPage = {
      rows: [row("r-0", "user", "older")],
      hasBefore: false,
      hasAfter: true,
      afterCursor: "after-0",
      cursorSeq: 1,
      edition: 1,
    };
    const p1: RowPage = {
      rows: [row("r-1", "assistant", "newer")],
      hasBefore: true,
      hasAfter: false,
      beforeCursor: "cursor-1",
      cursorSeq: 2,
      edition: 1,
    };
    const transport = createMockChatTransport([p0, p1]);
    const ref = { hostId: "local", sessionId: "s1" };
    const latest = await transport.fetchPage(ref, {});
    expect(latest.rows[0]!.id).toBe("r-1");
    expect(latest.hasBefore).toBe(true);
    const prev = await transport.fetchPage(ref, { beforeCursor: latest.beforeCursor });
    expect(prev.rows[0]!.id).toBe("r-0");
    expect(prev.hasAfter).toBe(true);
    const next = await transport.fetchPage(ref, { afterCursor: prev.afterCursor });
    expect(next.rows[0]!.id).toBe("r-1");
  });

  test("LocalAcpmuxTransport wraps client snapshots and emits live upserts", async () => {
    let listener: ((snap: never) => void) | undefined;
    const rows = [row("u1", "user", "hi"), row("a1", "assistant", "part", { streaming: true })];
    const transport = createLocalAcpmuxTransport({
      getSnapshot: () => ({ rows, canLoadOlder: false, isWorking: true, sessionId: "s1" }) as never,
      subscribe: (fn) => {
        listener = fn as never;
        return () => {
          listener = undefined;
        };
      },
      loadOlder: async () => {},
    });
    const page = await transport.fetchPage({ hostId: "local", sessionId: "s1" }, {});
    expect(page.rows.length).toBe(2);
    const events: string[] = [];
    const unsub = transport.subscribeLive({ hostId: "local", sessionId: "s1" }, { visible: true }, (ev) => {
      events.push(ev.kind);
    });
    listener?.({ rows, canLoadOlder: false, isWorking: true, sessionId: "s1" } as never);
    listener?.({
      rows: [rows[0]!, { ...rows[1]!, streaming: false }],
      canLoadOlder: false,
      isWorking: false,
      sessionId: "s1",
    } as never);
    unsub();
    expect(events).toEqual(["row_upsert", "turn_settled"]);
  });
});

describe("TimelineMinimap pretext-free helpers", () => {
  test("builds entries, windowed slots, and virtualizer jumps from rows without pretext", () => {
    const rows = [
      row("user-1", "user", "First prompt"),
      row("asst-2", "assistant", "First answer"),
      row("user-3", "user", "Second prompt"),
      row("asst-4", "assistant", "Second answer"),
    ];
    const model = buildMinimapModel({ rows, sessionId: "s-minimap", show: "prompts" });
    expect(model.entries.length).toBe(2);
    const slots = buildMinimapSlots({
      entries: model.entries,
      ranges: [[0, 2]],
      band: { first: 0, last: 1, lit: 1, end: 1 },
      activeIndex: 0,
    });
    expect(slots.length).toBe(2);
    expect(slots[0]?.kind === "tick" && slots[0].tone).toBe("active");
    expect(slots[1]?.kind === "tick" && slots[1].tone).toBe("current");

    const jumpedOffsets: number[] = [];
    jumpToVirtualTurn({
      virtualizer: {
        getItemStart: (idx) => (idx === 2 ? 420 : undefined),
        scrollToOffset: (offset) => jumpedOffsets.push(offset),
        scrollToIndex: () => {},
      } as never,
      turn: model.entries.at(1)!,
      topInset: 20,
    });
    expect(jumpedOffsets.length).toBe(1);
    expect(jumpedOffsets[0]).toBeLessThan(420);
  });
});

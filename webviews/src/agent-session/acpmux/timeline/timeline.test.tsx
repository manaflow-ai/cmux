// Tests for the clean, pretext-free chat timeline primitives, data stores, spacing, and keyboard navigation.
import { describe, expect, test } from "bun:test";
import { QueryClient } from "@tanstack/react-query";
import { ChatVirtualStore } from "../../../ui/chat/chatVirtualStore";
import type { AcpmuxRow } from "../model";
import { PromptHeads } from "../promptHeads";
import { LiveTailStore } from "./liveTailStore";
import { buildPageIndex, chatHistoryQueryKey, commitSettledRowsToCache } from "./useChatHistory";
import { EMPTY_ROW_SELECTION, selectedRowsCopyText, stepRowSelection } from "./rowNavigation";
import { estimateRowHeight, isScrollAnchorRow, rowGapKind } from "./rowSpacing";
import {
  INITIAL_MINIMAP_PHASE,
  buildMinimapModel,
  buildMinimapSlots,
  computeRailSlotCount,
  jumpToVirtualTurn,
  minimapPhaseReducer,
  scrubTargetAtClientY,
  slotIndexForTurn,
  turnIndexForSlot,
  visibleSlotBand,
} from "./timelineMinimapHelpers";
import {
  commitMinimapJump,
  commitMinimapScrub,
  createRemoteScrubState,
  deriveMinimapCardState,
} from "./timelineMinimapActions";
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
  test("builds 1:1 slots for short chats, proportional 0%..100% slots for 1,161-turn chats, and keeps card visible during scrub", () => {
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
      slotCount: 2,
      band: { firstSlot: 1, lastSlot: 1 },
      activeSlotIndex: 0,
    });
    expect(slots.length).toBe(2);
    expect(slots[0]?.tone).toBe("active");
    expect(slots[0]?.scaleX).toBe(1);
    expect(slots[1]?.tone).toBe("current");

    // Proportional full-thread mapping on a 1,161-turn conversation fits strictly inside 48 slots:
    // slot 0 == Turn 1 (0%), slot 47 == Turn 1,161 (100%), with monotonic inverse mapping.
    const slotCount = computeRailSlotCount(1161, 480);
    expect(slotCount).toBe(48);
    expect(turnIndexForSlot(0, slotCount, 1161)).toBe(0);
    expect(turnIndexForSlot(slotCount - 1, slotCount, 1161)).toBe(1160);
    expect(slotIndexForTurn(0, slotCount, 1161)).toBe(0);
    expect(slotIndexForTurn(580, slotCount, 1161)).toBe(24);
    expect(slotIndexForTurn(1160, slotCount, 1161)).toBe(47);

    // Phase state machine keeps the card and active tick synchronized through hover -> scrub -> release.
    let phase = INITIAL_MINIMAP_PHASE;
    phase = minimapPhaseReducer(phase, { type: "hover", turnIndex: 0 });
    expect(phase).toEqual({ kind: "hover", turnIndex: 0 });
    phase = minimapPhaseReducer(phase, { type: "scrubStart", turnIndex: 1 });
    expect(phase).toEqual({ kind: "scrub", turnIndex: 1 });
    // Browser focus fired on tick button during pointerdown must never knock the scrubber out of scrub phase.
    expect(minimapPhaseReducer(phase, { type: "focus", turnIndex: 1 })).toEqual({ kind: "scrub", turnIndex: 1 });
    const scrubCard = deriveMinimapCardState({
      entries: model.entries,
      phase,
      slotCount: 2,
      previews: {},
      boxTop: 200,
      foot: 700,
      viewportHeight: 800,
    });
    expect(scrubCard.visibleCard?.scrubbing).toBe(true);
    expect(scrubCard.activeSlotIndex).toBe(1);
    expect(scrubCard.cardCenter).toBe(215);
    expect(scrubCard.positionLabel).toBe("2 / 2");

    // Releasing outside the rail returns cleanly to idle; releasing inside transitions smoothly to hover.
    expect(minimapPhaseReducer(phase, { type: "scrubEnd", insideRail: false, turnIndex: 1 })).toEqual({ kind: "idle" });
    expect(minimapPhaseReducer(phase, { type: "scrubEnd", insideRail: true, turnIndex: 1 })).toEqual({
      kind: "hover",
      turnIndex: 1,
    });

    // Visible slot band operates directly in virtualizer scroll coordinates (including paddingStart).
    const band = visibleSlotBand({
      entries: model.entries,
      virtualizer: {
        getItemStart: (idx) => (idx === 0 ? 60 : idx === 2 ? 420 : 0),
        getItemEnd: (idx) => (idx === 0 ? 120 : idx === 2 ? 480 : 10),
      } as never,
      rowCount: rows.length,
      scrollOffset: 300,
      viewportHeight: 300,
      topInset: 0,
      foot: 300,
      slotCount: 2,
    });
    expect(band).toEqual({ firstSlot: 1, lastSlot: 1 });

    // Immediate jump routes through virtualizer.jumpToRow with topInset + LANDING_OFFSET.
    const jumpedRows: Array<{ id: string; topOffset: number | undefined }> = [];
    const loadedSeqs: number[] = [];
    jumpToVirtualTurn({
      virtualizer: {
        jumpToRow: (id, topOffset) => {
          jumpedRows.push({ id, topOffset });
          return true;
        },
        getItemStart: () => 420,
        scrollToOffset: () => {},
        scrollToIndex: () => {},
      } as never,
      turn: model.entries.at(1)!,
      topInset: 20,
    });
    expect(jumpedRows).toEqual([{ id: "user-3", topOffset: 55 }]);

    // Unloaded jumps defer remote loadThrough until allowRemoteLoad (pointerup / click), never mid-drag.
    const unloaded = buildMinimapModel({
      rows: [row("user-50", "user", "Latest")],
      sessionId: "s-unloaded",
      show: "prompts",
      earlier: PromptHeads.of([{ seq: 10, at: 1000, text: "Earlier turn", reply: "Earlier reply" }]),
    });
    commitMinimapJump({
      turnIndex: 0,
      entries: unloaded.entries,
      virtualizer: {
        jumpToRow: (id, topOffset) => {
          jumpedRows.push({ id, topOffset });
          return false;
        },
      } as never,
      topInset: 0,
      warmIndexOnce: () => {},
      loadThrough: async (seq) => {
        loadedSeqs.push(seq);
        return true;
      },
      allowRemoteLoad: false,
    });
    expect(loadedSeqs).toEqual([]);
    commitMinimapJump({
      turnIndex: 0,
      entries: unloaded.entries,
      virtualizer: {
        jumpToRow: (id, topOffset) => {
          jumpedRows.push({ id, topOffset });
          return false;
        },
      } as never,
      topInset: 0,
      warmIndexOnce: () => {},
      loadThrough: async (seq) => {
        loadedSeqs.push(seq);
        return true;
      },
      allowRemoteLoad: true,
    });
    expect(loadedSeqs).toEqual([10]);
  });

  test("ChatVirtualStore.jumpToRow unfollows, lands immediately on loaded rows, and resolves deferred jumps atomically after loadThrough", () => {
    let rows = [row("user-100", "user", "Latest prompt"), row("asst-101", "assistant", "Latest reply")];
    let scrollTop = 0;
    const fakeEl = {
      get scrollTop() {
        return scrollTop;
      },
      set scrollTop(v: number) {
        scrollTop = Math.max(0, Math.min(v, fakeEl.scrollHeight - fakeEl.clientHeight));
      },
      clientHeight: 400,
      clientWidth: 800,
      scrollHeight: 400,
      addEventListener: () => {},
      removeEventListener: () => {},
      getBoundingClientRect: () => ({ width: 800, height: 400, top: 0, left: 0, right: 800, bottom: 400 }),
      ownerDocument: {
        addEventListener: () => {},
        removeEventListener: () => {},
        defaultView: undefined,
      },
    } as unknown as HTMLDivElement;

    const makeOpts = (list: AcpmuxRow[]) => ({
      count: list.length,
      items: list,
      getItemKey: (i: number) => list[i]?.id ?? i,
      estimateSize: () => 200,
      getIndexById: (id: string) => list.findIndex((r) => r.id === id),
      paddingStart: 16,
      paddingEnd: 16,
    });

    const store = new ChatVirtualStore(makeOpts(rows));
    const detach = store.attach(fakeEl);
    expect(store.getSnapshot().isFollowing).toBe(true);

    // Jump to an unloaded row (simulating click on Turn 1 of a 1,161-turn thread before loadThrough resolves).
    expect(store.jumpToRow("user-1", 55)).toBe(false);
    expect(store.getSnapshot().isFollowing).toBe(false);

    // Simulate loadThrough replacing/prepending older rows and React committing the expanded spacer height.
    rows = [
      row("user-0", "user", "Turn 0"),
      row("user-1", "user", "Turn 1"),
      row("asst-1", "assistant", "Reply 1"),
      row("user-2", "user", "Turn 2"),
      row("asst-2", "assistant", "Reply 2"),
      row("user-100", "user", "Latest prompt"),
      row("asst-101", "assistant", "Latest reply"),
    ];
    store.updateOptions(makeOpts(rows));
    (fakeEl as { scrollHeight: number }).scrollHeight = store.getSnapshot().totalSize;
    store.syncScrollAfterCommit(store.getSnapshot().totalSize);

    // user-1 is at index 1 => start = 16 + 200 = 216; desired = 216 - 55 = 161.
    expect(store.getSnapshot().isFollowing).toBe(false);
    expect(scrollTop).toBe(161);

    // Explicit scrollToOffset also leaves follow mode and never snaps back to bottom on subsequent commit.
    store.scrollToEnd();
    expect(store.getSnapshot().isFollowing).toBe(true);
    store.scrollToOffset(100);
    expect(store.getSnapshot().isFollowing).toBe(false);
    store.syncScrollAfterCommit(store.getSnapshot().totalSize);
    expect(scrollTop).toBe(100);

    if (typeof detach === "function") detach();
  });

  test("ChatVirtualStore keeps jumped turn pixel-locked when same-day loadOlder removes its leading date divider", () => {
    let rows: AcpmuxRow[] = [row("user-999", "user", "Tail prompt"), row("asst-1000", "assistant", "Tail reply")];
    let scrollTop = 0;
    const listeners = new Map<string, Set<() => void>>();
    const fakeEl = {
      get scrollTop() {
        return scrollTop;
      },
      set scrollTop(v: number) {
        scrollTop = Math.max(0, Math.min(v, Math.max(0, fakeEl.scrollHeight - fakeEl.clientHeight)));
      },
      clientHeight: 400,
      clientWidth: 800,
      scrollHeight: 432,
      addEventListener: (type: string, fn: () => void) => {
        let set = listeners.get(type);
        if (!set) {
          set = new Set();
          listeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener: (type: string, fn: () => void) => listeners.get(type)?.delete(fn),
      getBoundingClientRect: () => ({ width: 800, height: 400, top: 0, left: 0, right: 800, bottom: 400 }),
      ownerDocument: {
        addEventListener: () => {},
        removeEventListener: () => {},
        defaultView: undefined,
      },
    } as unknown as HTMLDivElement;

    const makeOpts = (list: AcpmuxRow[]) => ({
      count: list.length,
      items: list,
      getItemKey: (i: number) => list[i]?.id ?? i,
      estimateSize: (i: number) => (list[i]?.kind === "date" ? 60 : 200),
      getIndexById: (id: string) => list.findIndex((r) => r.id === id),
      isStableAnchorIndex: (i: number) => list[i]?.kind !== "date",
      paddingStart: 16,
      paddingEnd: 16,
    });

    const store = new ChatVirtualStore(makeOpts(rows));
    const detach = store.attach(fakeEl);

    // Jump to unloaded turn user-626; jumpWindow replaces rows with leading ephemeral date-user-626 divider.
    expect(store.jumpToRow("user-626", 55)).toBe(false);
    rows = [
      row("date-user-626", "date", "Saturday"),
      row("user-626", "user", "Turn 626"),
      row("asst-626", "assistant", "Answer 626"),
      row("user-627", "user", "Turn 627"),
      row("asst-627", "assistant", "Answer 627"),
    ];
    store.updateOptions(makeOpts(rows));
    (fakeEl as { scrollHeight: number }).scrollHeight = store.getSnapshot().totalSize;
    store.syncScrollAfterCommit(store.getSnapshot().totalSize);
    // date-user-626 is [16..76], user-626 starts at 76 => desired = 76 - 55 = 21.
    expect(scrollTop).toBe(21);

    // Async browser scroll event fires at scrollTop=21 (inside date-user-626); must NOT overwrite stable user-626 anchor.
    for (const fn of listeners.get("scroll") ?? []) fn();

    // Same-day loadOlder prepends 20 older rows above user-626 and replaces date-user-626 with date-user-606!
    const older: AcpmuxRow[] = [row("date-user-606", "date", "Saturday")];
    for (let i = 606; i < 626; i += 1) older.push(row(`user-${i}`, "user", `Turn ${i}`));
    rows = [...older, ...rows.slice(1)];
    store.updateOptions(makeOpts(rows));
    (fakeEl as { scrollHeight: number }).scrollHeight = store.getSnapshot().totalSize;
    store.syncScrollAfterCommit(store.getSnapshot().totalSize);

    // user-626 shifted by +20 * 200 = +4000px (start = 76 + 4000 = 4076); scrollTop must stay locked at 4076 - 55 = 4021!
    expect(scrollTop).toBe(4021);
    if (typeof detach === "function") detach();
  });

  test("commitMinimapScrub scrubs loaded turns continuously to maxScroll and single-flight coalesces unloaded drags", async () => {
    const loadedRows = [
      row("user-1", "user", "First prompt"),
      row("asst-1", "assistant", "First reply"),
      row("user-2", "user", "Second prompt"),
      row("asst-2", "assistant", "Second reply"),
    ];
    const model = buildMinimapModel({ rows: loadedRows, sessionId: "s-scrub", show: "prompts" });
    const railEl = {
      getBoundingClientRect: () => ({ top: 100, height: 20, left: 16, right: 52, bottom: 120, width: 36 }),
    } as unknown as HTMLElement;

    const writtenOffsets: number[] = [];
    const jumpedRows: Array<{ id: string; topOffset: number | undefined }> = [];
    const fakeVirt = {
      getSnapshot: () => ({ totalSize: 2400, viewportHeight: 400 }),
      getItemStart: (index: number) => [35, 200, 1035, 1200][index],
      scrollToOffset: (offset: number) => writtenOffsets.push(offset),
      jumpToRow: (id: string, topOffset?: number) => {
        jumpedRows.push({ id, topOffset });
        return true;
      },
    } as never;

    const remote = createRemoteScrubState();
    // Drag halfway through turn 0 (clientY = 105 -> ratio 0.25 -> lo=0, frac=0.5 => midpoint between 0 and 1000 = 500)
    const midTurn0 = scrubTargetAtClientY(railEl, 2, 105)!;
    commitMinimapScrub({
      target: midTurn0,
      entries: model.entries,
      virtualizer: fakeVirt,
      topInset: 0,
      sessionId: "s-scrub",
      warmIndexOnce: () => {},
      remoteState: remote,
      snapToTurn: false,
    });
    expect(writtenOffsets.at(-1)).toBe(500);

    // Drag to very bottom (clientY = 120 -> ratio 1.0 -> reaches maxScroll = 2400 - 400 = 2000, past last turn start!)
    const bottom = scrubTargetAtClientY(railEl, 2, 120)!;
    commitMinimapScrub({
      target: bottom,
      entries: model.entries,
      virtualizer: fakeVirt,
      topInset: 0,
      sessionId: "s-scrub",
      warmIndexOnce: () => {},
      remoteState: remote,
      snapToTurn: false,
    });
    expect(writtenOffsets.at(-1)).toBe(2000);

    // Unloaded turns: rapid mousemove across 3 unloaded turns runs single-flight and coalesces intermediate moves.
    const unloaded = buildMinimapModel({
      rows: [row("user-900", "user", "Tail")],
      sessionId: "s-remote",
      show: "prompts",
      earlier: PromptHeads.of([
        { seq: 10, at: 1000, text: "T1", reply: "R1" },
        { seq: 20, at: 2000, text: "T2", reply: "R2" },
        { seq: 30, at: 3000, text: "T3", reply: "R3" },
      ]),
    });
    const resolvers: Array<() => void> = [];
    const requestedSeqs: number[] = [];
    const loadThrough = (seq: number) =>
      new Promise<boolean>((resolve) => {
        requestedSeqs.push(seq);
        resolvers.push(() => resolve(true));
      });
    const remoteState = createRemoteScrubState();
    const fireMove = (idx: number) =>
      commitMinimapScrub({
        target: { turnIndex: idx, loTurnIndex: idx, fraction: 0, ratio: idx / 3 },
        entries: unloaded.entries,
        virtualizer: fakeVirt,
        topInset: 0,
        sessionId: "s-remote",
        warmIndexOnce: () => {},
        loadThrough,
        remoteState,
        snapToTurn: false,
      });

    fireMove(2); // starts seq 30 immediately
    fireMove(1); // queued seq 20 while seq 30 is in flight
    fireMove(0); // overwrites queue with latest seq 10 (seq 20 coalesced away!)
    expect(requestedSeqs).toEqual([30]);

    resolvers.shift()!();
    await Promise.resolve();
    await Promise.resolve();
    // Immediately pumped latest dragged target (seq 10), skipping stale seq 20!
    expect(requestedSeqs).toEqual([30, 10]);
    expect(jumpedRows.slice(-2).map((j) => j.id)).toEqual(["user-30", "user-10"]);
  });
});

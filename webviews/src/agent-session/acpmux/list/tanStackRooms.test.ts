import { describe, expect, test } from "bun:test";
import { type VirtualItem } from "@tanstack/react-virtual";
import { type AcpmuxRow } from "../model";
import { DATE, LIVE_THINKING, THINKING, WORKED } from "../conversation/turns";
import { nextOpenedState, type OpenedState } from "../transcript/openFade";
import {
  SCROLL_PREVIOUS_ITEM_PEEK,
  StackRoomTracker,
  TailRoomTracker,
  computeFootRoom,
  computeLiveTailRoom,
  computeSendTopPlan,
  didTakeSession,
  geometryFromMeasurements,
  isLiveLineRow,
  isSameSendTopPrompt,
  promptLandedInRows,
  reconcileClampedScrollTop,
  snapshotGeometryFromMeasurements,
} from "./tanStackRooms";
import { initialSentPromptsState, reconcileSentPrompts } from "./useSentPrompts";

function row(id: string, kind: AcpmuxRow["kind"], extra: Partial<AcpmuxRow> = {}): AcpmuxRow {
  return { id, version: 1, at: 1000, kind, text: id, ...extra };
}

function makeMeasurements(
  heights: number[],
  gap = 12,
): {
  measurements: VirtualItem[];
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
} {
  const measurements: VirtualItem[] = [];
  const estimateHeights = new Float64Array(heights);
  const estimateGaps = new Float64Array(heights.length);
  let y = 0;
  for (let i = 0; i < heights.length; i += 1) {
    estimateGaps[i] = i > 0 ? gap : 0;
    const gapBelow = i + 1 < heights.length ? gap : 0;
    const size = heights[i]! + gapBelow;
    measurements.push({ key: i, index: i, start: y, end: y + size, size, lane: 0 });
    y += size;
  }
  return { measurements, estimateHeights, estimateGaps };
}

describe("StackRoomTracker", () => {
  test("holds cleared composer height on multi-line send even with subpixel dock/card rounding, then absorbs streaming growth", () => {
    let now = 1000;
    const tracker = new StackRoomTracker(() => now);
    const initialRows = [row("u1", "user"), row("a1", "assistant")];
    const h0 = new Float64Array([48, 80]);
    const g0 = new Float64Array([0, 12]);

    const p0 = { space: 234.8, tray: 0, notice: 0, copy: 0, card: 194.75, queuedKey: "" };
    const r0 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p0,
      rows: initialRows,
      estimateHeights: h0,
      estimateGaps: g0,
      follows: true,
      running: false,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    expect(r0.reach).toBeCloseTo(234.8, 2);
    tracker.commit("s1", r0, p0.space, p0.tray, p0.notice, p0.copy, p0.card, p0.queuedKey, initialRows, h0, g0);

    // Frame 1 (Enter): sends bumps 0 -> 1, optimistic prompt + send header + thinking line mount;
    // dock ResizeObserver has not delivered the composer collapse yet.
    now = 1008;
    const sentRows = [
      ...initialRows,
      row("local-p2", "user", { pending: true }),
      row(`${WORKED}-local-p2`, WORKED, { turnPhase: "running" }),
      row(LIVE_THINKING, THINKING, { below: true }),
    ];
    const h1 = new Float64Array([48, 80, 64, 24, 32]);
    const g1 = new Float64Array([0, 12, 16, 8, 8]);
    const r1 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p0,
      rows: sentRows,
      estimateHeights: h1,
      estimateGaps: g1,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 1,
      withdrawnKey: "",
    });
    expect(r1.reach).toBeCloseTo(234.8, 2);
    tracker.commit("s1", r1, p0.space, p0.tray, p0.notice, p0.copy, p0.card, p0.queuedKey, sentRows, h1, g1);

    // Frame 2 (ResizeObserver on dock): composer collapses from 194.75 -> 48 (dock 234.8 -> 88).
    // `cleared` must hold the 146.75px collapse and snap the 0.05px subpixel diff so reach stays exact.
    now = 1025;
    const p2 = { space: 88, tray: 0, notice: 0, copy: 0, card: 48, queuedKey: "" };
    const r2 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p2,
      rows: sentRows,
      estimateHeights: h1,
      estimateGaps: g1,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 1,
      withdrawnKey: "",
    });
    expect(r2.cleared).toBeCloseTo(146.75, 2);
    expect(r2.reach).toBe(r1.reach);
    expect(Math.ceil(r2.reach! + 12)).toBe(Math.ceil(r1.reach! + 12));
    tracker.commit("s1", r2, p2.space, p2.tray, p2.notice, p2.copy, p2.card, p2.queuedKey, sentRows, h1, g1);

    // Frame 3: streaming reply grows rows by +60px -> consumes 60px of cleared room cleanly.
    now = 1200;
    const streamedRows = [...sentRows.slice(0, -1), row("a2", "assistant", { streaming: true }), sentRows.at(-1)!];
    const h3 = new Float64Array([48, 80, 64, 24, 52, 32]);
    const g3 = new Float64Array([0, 12, 16, 8, 8, 8]);
    const r3 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p2,
      rows: streamedRows,
      estimateHeights: h3,
      estimateGaps: g3,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 1,
      withdrawnKey: "",
    });
    expect(r3.cleared).toBeLessThan(r2.cleared);
    expect(r3.reach!).toBeCloseTo(88 + r3.cleared, 1);
  });

  test("holds dequeued queue card room until user_message lands and keeps scrolled-up reach frozen", () => {
    let now = 2000;
    const tracker = new StackRoomTracker(() => now);
    const rows0 = [row("u1", "user"), row("a1", "assistant")];
    const h0 = new Float64Array([48, 80]);
    const g0 = new Float64Array([0, 12]);

    const p0 = { space: 132, tray: 0, notice: 0, copy: 0, card: 48, queuedKey: "q1" };
    const r0 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p0,
      rows: rows0,
      estimateHeights: h0,
      estimateGaps: g0,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    tracker.commit("s1", r0, p0.space, p0.tray, p0.notice, p0.copy, p0.card, p0.queuedKey, rows0, h0, g0);

    // Queue card leaves before user_message row arrives: room holds 44px.
    now = 2016;
    const p1 = { space: 88, tray: 0, notice: 0, copy: 0, card: 48, queuedKey: "" };
    const r1 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p1,
      rows: rows0,
      estimateHeights: h0,
      estimateGaps: g0,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    expect(r1.sent).toBeCloseTo(44, 1);
    expect(r1.reach).toBe(132);
    expect(r1.until).toBe(3016);
    tracker.commit("s1", r1, p1.space, p1.tray, p1.notice, p1.copy, p1.card, p1.queuedKey, rows0, h0, g0);

    // Prompt row lands -> held queue room releases atomically.
    now = 2050;
    const rows2 = [...rows0, row("user-9", "user", { promptId: "q1" })];
    const h2 = new Float64Array([48, 80, 48]);
    const g2 = new Float64Array([0, 12, 16]);
    const r2 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p1,
      rows: rows2,
      estimateHeights: h2,
      estimateGaps: g2,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    expect(promptLandedInRows(rows2, "q1")).toBe(true);
    expect(r2.sent).toBe(0);
    expect(r2.reach).toBe(88);
    tracker.commit("s1", r2, p1.space, p1.tray, p1.notice, p1.copy, p1.card, p1.queuedKey, rows2, h2, g2);

    // Scrolled up: dock grows/shrinks, reach stays frozen.
    now = 2100;
    const p3 = { space: 180, tray: 0, notice: 0, copy: 0, card: 140, queuedKey: "" };
    const r3 = tracker.plan({
      session: "s1",
      tookSession: false,
      ...p3,
      rows: rows2,
      estimateHeights: h2,
      estimateGaps: g2,
      follows: false,
      running: true,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    expect(r3.reach).toBe(88);
  });

  test("resets cleanly on session switch while preserving across empty-to-session adoption", () => {
    const tracker = new StackRoomTracker(() => 1000);
    const rows = [row("local-p1", "user", { pending: true }), row(LIVE_THINKING, THINKING, { below: true })];
    const h = new Float64Array([48, 32]);
    const g = new Float64Array([0, 8]);
    expect(isLiveLineRow(rows[1]!)).toBe(true);

    const p0 = { space: 140, tray: 0, notice: 0, copy: 0, card: 100, queuedKey: "" };
    const r0 = tracker.plan({
      session: "",
      tookSession: false,
      ...p0,
      rows,
      estimateHeights: h,
      estimateGaps: g,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 1,
      withdrawnKey: "",
    });
    tracker.commit("", r0, p0.space, p0.tray, p0.notice, p0.copy, p0.card, p0.queuedKey, rows, h, g);

    // Adopting session id keeps the active send window so composer collapse still holds.
    const p1 = { space: 88, tray: 0, notice: 0, copy: 0, card: 48, queuedKey: "" };
    const r1 = tracker.plan({
      session: "sess-1",
      tookSession: true,
      ...p1,
      rows,
      estimateHeights: h,
      estimateGaps: g,
      follows: true,
      running: true,
      restExtra: 12,
      sends: 1,
      withdrawnKey: "",
    });
    expect(r1.cleared).toBeCloseTo(52, 1);
    expect(r1.reach).toBe(140);
    tracker.commit("sess-1", r1, p1.space, p1.tray, p1.notice, p1.copy, p1.card, p1.queuedKey, rows, h, g);

    // Switching to another session clears held room immediately.
    const r2 = tracker.plan({
      session: "sess-2",
      tookSession: false,
      ...p1,
      rows,
      estimateHeights: h,
      estimateGaps: g,
      follows: true,
      running: false,
      restExtra: 12,
      sends: 0,
      withdrawnKey: "",
    });
    expect(r2.cleared).toBe(0);
    expect(r2.reach).toBe(88);
  });

  test("measuredGrowth sees in-place row growth and giveTray releases an opened tray on wheel down", () => {
    const tracker = new StackRoomTracker(() => 5000);
    const rows = [row("u1", "user"), row("a1", "assistant")];
    const m0 = makeMeasurements([48, 80]);
    const p0 = { space: 120, tray: 32, notice: 0, copy: 0, card: 88, queuedKey: "" };
    const r0 = tracker.plan({
      session: "s-tray",
      tookSession: false,
      ...p0,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: true,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
    });
    const g0 = snapshotGeometryFromMeasurements(rows, m0.measurements, m0.estimateHeights, m0.estimateGaps, 0, 0);
    tracker.commit(
      "s-tray",
      r0,
      p0.space,
      p0.tray,
      p0.notice,
      p0.copy,
      p0.card,
      p0.queuedKey,
      rows,
      m0.estimateHeights,
      m0.estimateGaps,
      {
        rows,
        geometry: g0,
        end: g0.totalHeight,
        viewTop: 0,
      },
    );

    // User opens the tray (+120px): tray lies over the foot, reach stays 120, opened is 120.
    expect(tracker.setToggled(true)).toBe(true);
    const p1 = { space: 240, tray: 152, notice: 0, copy: 0, card: 88, queuedKey: "" };
    const r1 = tracker.plan({
      session: "s-tray",
      tookSession: false,
      ...p1,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: true,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
    });
    expect(r1.reach).toBe(120);
    expect(r1.opened).toBe(120);
    tracker.commit(
      "s-tray",
      r1,
      p1.space,
      p1.tray,
      p1.notice,
      p1.copy,
      p1.card,
      p1.queuedKey,
      rows,
      m0.estimateHeights,
      m0.estimateGaps,
      {
        rows,
        geometry: g0,
        end: g0.totalHeight,
        viewTop: 0,
      },
    );

    // Mutate m0.measurements in place (as @tanstack/virtual-core does for its single-lane buffer)
    // to grow `a1` by +10px without changing `rows`: snapshot protects `before` so measuredGrowth is 10.
    m0.measurements[1]!.size = 90;
    m0.measurements[1]!.end = m0.measurements[1]!.start + 90;
    const g1 = geometryFromMeasurements(rows.length, m0.measurements, m0.estimateHeights, m0.estimateGaps, 0);
    const measured = tracker.measuredGrowth("s-tray", false, rows, g1);
    expect(measured.grew).toBeCloseTo(10, 1);

    const r2 = tracker.plan({
      session: "s-tray",
      tookSession: false,
      ...p1,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: true,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
      rowsGrew: measured.grew,
    });
    expect(r2.reach).toBe(240);
    expect(r2.opened).toBe(0);

    // Wheel-down giveTray takes an opened tray into the room immediately.
    const tracker2 = new StackRoomTracker(() => 5000);
    const b0 = tracker2.plan({
      session: "s-wheel",
      tookSession: false,
      ...p0,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: true,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
    });
    tracker2.commit(
      "s-wheel",
      b0,
      p0.space,
      p0.tray,
      p0.notice,
      p0.copy,
      p0.card,
      p0.queuedKey,
      rows,
      m0.estimateHeights,
      m0.estimateGaps,
    );
    tracker2.setToggled(true);
    const b1 = tracker2.plan({
      session: "s-wheel",
      tookSession: false,
      ...p1,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: true,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
    });
    tracker2.commit(
      "s-wheel",
      b1,
      p1.space,
      p1.tray,
      p1.notice,
      p1.copy,
      p1.card,
      p1.queuedKey,
      rows,
      m0.estimateHeights,
      m0.estimateGaps,
    );
    expect(tracker2.giveTray()).toBe(true);
    const b2 = tracker2.plan({
      session: "s-wheel",
      tookSession: false,
      ...p1,
      rows,
      estimateHeights: m0.estimateHeights,
      estimateGaps: m0.estimateGaps,
      follows: false,
      running: true,
      restExtra: 56,
      sends: 0,
      withdrawnKey: "",
    });
    expect(b2.reach).toBe(240);
  });
});

describe("TailRoomTracker", () => {
  test("holds room when an Antigravity/Gemini thought auto-folds mid-turn and releases as reply streams", () => {
    const tracker = new TailRoomTracker();
    const rowsStreaming = [
      row("u1", "user"),
      row("a1", "assistant"),
      row("local-p2", "user"),
      row("act-1", "activity", { streaming: true }),
      row(LIVE_THINKING, THINKING, { below: true }),
    ];
    const mStreaming = makeMeasurements([48, 80, 48, 150, 32]);
    const t0 = tracker.plan({
      session: "agy-1",
      tookSession: false,
      rows: rowsStreaming,
      ...mStreaming,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t0?.hold ?? 0).toBe(0);
    tracker.commit(
      "agy-1",
      t0,
      rowsStreaming,
      mStreaming.measurements,
      mStreaming.estimateHeights,
      mStreaming.estimateGaps,
      0,
      0,
    );

    // Thought finishes streaming and auto-folds from 150px -> 24px (-126px).
    const rowsFolded = [
      ...rowsStreaming.slice(0, 3),
      row("act-1", "activity", { version: 2, streaming: false }),
      rowsStreaming[4]!,
    ];
    const mFolded = makeMeasurements([48, 80, 48, 24, 32]);
    const t1 = tracker.plan({
      session: "agy-1",
      tookSession: false,
      rows: rowsFolded,
      ...mFolded,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t1?.hold).toBeCloseTo(126, 1);
    tracker.commit("agy-1", t1, rowsFolded, mFolded.measurements, mFolded.estimateHeights, mFolded.estimateGaps, 0, 0);

    // Assistant reply streams (+70px) into the held room without jumping rows above.
    const rowsReply = [...rowsFolded.slice(0, 4), row("a2", "assistant", { streaming: true }), rowsFolded[4]!];
    const mReply = makeMeasurements([48, 80, 48, 24, 58, 32]);
    const t2 = tracker.plan({
      session: "agy-1",
      tookSession: false,
      rows: rowsReply,
      ...mReply,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t2?.hold).toBeCloseTo(56, 1);
    tracker.commit("agy-1", t2, rowsReply, mReply.measurements, mReply.estimateHeights, mReply.estimateGaps, 0, 0);

    // Explicit drop (Jump to latest / quiet timer) clears hold.
    expect(tracker.drop()).toBe(true);
    expect(tracker.drop()).toBe(false);
  });

  test("does not hold blank tail room when a queuedPrompts transcript row shrinks or leaves on dequeue", () => {
    const tracker = new TailRoomTracker();
    const rowsWithQueue = [
      row("u1", "user"),
      row("a1", "assistant"),
      row("u2", "user"),
      row("act-1", "activity", { streaming: true }),
      row("pane-queued-prompts", "queuedPrompts"),
    ];
    const m0 = makeMeasurements([48, 80, 48, 150, 152]);
    const t0 = tracker.plan({
      session: "s-queue",
      tookSession: false,
      rows: rowsWithQueue,
      ...m0,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t0?.hold ?? 0).toBe(0);
    tracker.commit("s-queue", t0, rowsWithQueue, m0.measurements, m0.estimateHeights, m0.estimateGaps, 0, 0);

    // One queued prompt dequeues: queuedPrompts shrinks by 76px while turn is still running -> hold stays 0.
    const m1 = makeMeasurements([48, 80, 48, 150, 76]);
    const t1 = tracker.plan({
      session: "s-queue",
      tookSession: false,
      rows: rowsWithQueue,
      ...m1,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t1?.hold ?? 0).toBe(0);
    tracker.commit("s-queue", t1, rowsWithQueue, m1.measurements, m1.estimateHeights, m1.estimateGaps, 0, 0);

    // Last queued prompt leaves AND an Antigravity thought folds by 126px in the same pass:
    // only the thought shrink (126px) is held, not the removed queuedPrompts box.
    const rowsNoQueue = [
      row("u1", "user"),
      row("a1", "assistant"),
      row("u2", "user"),
      row("act-1", "activity", { version: 2, streaming: false }),
    ];
    const m2 = makeMeasurements([48, 80, 48, 24]);
    const t2 = tracker.plan({
      session: "s-queue",
      tookSession: false,
      rows: rowsNoQueue,
      ...m2,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t2?.hold).toBeCloseTo(126, 1);
  });

  test("protects committed geometry snapshot when virtualizer mutates measurements in place", () => {
    const tracker = new TailRoomTracker();
    const rows = [
      row("u1", "user"),
      row("act-1", "activity", { streaming: true }),
      row("pane-queued-prompts", "queuedPrompts"),
    ];
    const m = makeMeasurements([48, 150, 152]);
    const t0 = tracker.plan({
      session: "s-mut",
      tookSession: false,
      rows,
      ...m,
      shift: 0,
      follows: true,
      running: true,
    });
    tracker.commit("s-mut", t0, rows, m.measurements, m.estimateHeights, m.estimateGaps, 0, 0);

    // Mutate `m.measurements` in place: `act-1` shrinks 150 -> 50 (-100) AND `queuedPrompts` shrinks 152 -> 76 (-76).
    // Only the thought shrink (-100) should be held; `boxesGave` must still see the pre-mutation queuedPrompts height.
    m.measurements[1]!.size = 50 + 12;
    m.measurements[1]!.end = m.measurements[1]!.start + 62;
    m.measurements[2]!.start = m.measurements[1]!.end;
    m.measurements[2]!.size = 76;
    m.measurements[2]!.end = m.measurements[2]!.start + 76;

    const t1 = tracker.plan({
      session: "s-mut",
      tookSession: false,
      rows,
      ...m,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t1?.hold).toBeCloseTo(100, 1);
  });

  test("does not invent phantom tail hold when unmeasured chat-switch estimates shrink on first DOM measurement", () => {
    const tracker = new TailRoomTracker();
    const rows = [
      row("u1", "user"),
      row("a1", "assistant", { streaming: true, text: "line 1\nline 2\nline 3\nline 4" }),
    ];
    const estimated = makeMeasurements([48, 220]);
    const t0 = tracker.plan({
      session: "s-switch",
      tookSession: false,
      rows,
      ...estimated,
      shift: 0,
      follows: true,
      running: true,
    });
    // Commit with uncached tail rows (estimate-only before first DOM measurement).
    tracker.commit(
      "s-switch",
      t0,
      rows,
      estimated.measurements,
      estimated.estimateHeights,
      estimated.estimateGaps,
      0,
      0,
      () => false,
    );

    // First DOM measurement is shorter than the initial estimate (220 -> 60).
    // Must not hold phantom bottom padding that would later drop after TAIL_ROOM_QUIET_MS.
    const measured = makeMeasurements([48, 60]);
    const t1 = tracker.plan({
      session: "s-switch",
      tookSession: false,
      rows,
      ...measured,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t1?.hold ?? 0).toBe(0);

    // Once committed with measured DOM sizes, a genuine mid-turn shrink (60 -> 24) IS held.
    tracker.commit(
      "s-switch",
      t1,
      rows,
      measured.measurements,
      measured.estimateHeights,
      measured.estimateGaps,
      0,
      0,
      () => true,
    );
    const shrunk = makeMeasurements([48, 24]);
    const t2 = tracker.plan({
      session: "s-switch",
      tookSession: false,
      rows,
      ...shrunk,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t2?.hold).toBeCloseTo(36, 1);

    // Resetting (e.g. tab hidden/released or session pendingScroll) clears prevMeasured too.
    tracker.reset("s-switch");
    const t3 = tracker.plan({
      session: "s-switch",
      tookSession: false,
      rows,
      ...shrunk,
      shift: 0,
      follows: true,
      running: true,
    });
    expect(t3?.hold ?? 0).toBe(0);
  });
});

describe("send-top, footRoom, liveTailFloor, scrollTop clamp, session adoption, and sentPromptIds", () => {
  test("didTakeSession adopts session when first prompt and sessionId land together, but not on existing-chat click", () => {
    const firstPromptRows = [row("local-p1", "user", { pending: true, text: "hi" }), row(LIVE_THINKING, "thinking")];
    // First prompt + sessionId land together in one render with sends rising (shownHadRows === false).
    expect(
      didTakeSession({
        switched: true,
        shownSessionKey: "",
        shownHadRows: false,
        shownSends: 0,
        sessionKey: "sess-new",
        positionedIsSessionless: false,
        openAt: false,
        canLoadOlder: false,
        canLoadNewer: false,
        sends: 1,
        rows: firstPromptRows,
      }),
    ).toBe(true);

    // Pending first prompt + live line landing together even before sends increments.
    expect(
      didTakeSession({
        switched: true,
        shownSessionKey: "",
        shownHadRows: false,
        shownSends: 0,
        sessionKey: "sess-new",
        positionedIsSessionless: false,
        openAt: false,
        canLoadOlder: false,
        canLoadNewer: false,
        sends: 0,
        rows: firstPromptRows,
      }),
    ).toBe(true);

    // Clicking an existing historical chat from an empty New Tab must NOT adopt (needs pendingScroll).
    expect(
      didTakeSession({
        switched: true,
        shownSessionKey: "",
        shownHadRows: false,
        shownSends: 2,
        sessionKey: "sess-existing",
        positionedIsSessionless: false,
        openAt: false,
        canLoadOlder: false,
        canLoadNewer: false,
        sends: 2,
        rows: [row("u1", "user"), row("a1", "assistant")],
      }),
    ).toBe(false);
  });

  test("reconcileSentPrompts survives session adoption and optimistic local-<promptId> -> canonical user-<seq> settlement", () => {
    const prevRows = [row("u1", "user"), row("a1", "assistant")];
    let state = initialSentPromptsState(prevRows, 0);

    // User sends a follow-up prompt; optimistic local-p42 lands.
    const optimisticRow = row("local-p42", "user", {
      pending: true,
      delivery: { state: "sending", promptId: "p42", sessionId: "s1", sentAt: 1000 },
    });
    const rowsWithOptimistic = [...prevRows, optimisticRow, row(LIVE_THINKING, "thinking")];
    state = reconcileSentPrompts(state, rowsWithOptimistic, prevRows, 1, false);
    expect(state.ids.has("local-p42")).toBe(true);
    expect(state.pendingCount).toBe(0);
    expect(state.unsettledCanonical.has("p42")).toBe(true);

    // Session adoption passes switched: false so sentPromptIds survives intact.
    state = reconcileSentPrompts(state, rowsWithOptimistic, rowsWithOptimistic, 1, false);
    expect(state.ids.has("local-p42")).toBe(true);

    // Optimistic row settles to canonical user-7 with promptId: "p42" while pendingCount === 0.
    const settledRows = [
      ...prevRows,
      row("user-7", "user", { promptId: "p42" }),
      row(LIVE_THINKING, "thinking", { verbKey: "user-7" }),
    ];
    state = reconcileSentPrompts(state, settledRows, rowsWithOptimistic, 1, false);
    expect(state.ids.has("user-7")).toBe(true);
    expect(state.unsettledCanonical.size).toBe(0);

    // computeSendTopPlan stays anchored on user-7 after settlement (sendTopRoom does not collapse to 0).
    const measurements = [
      { start: 0, end: 200 },
      { start: 200, end: 400 },
      { start: 400, end: 460 },
      { start: 460, end: 500 },
    ];
    const plan = computeSendTopPlan({
      sendTop: true,
      sessionId: "s1",
      rows: settledRows,
      sentPromptIds: state.ids,
      measurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 0,
      origin: 0,
      baseBottomPadding: 100,
      prevState: { session: "s1", promptId: "local-p42", room: 544 },
    });
    expect(plan.promptId).toBe("user-7");
    expect(plan.room).toBeGreaterThan(0);

    // Settlement in the same render as a second send does not steal the second send's pending slot.
    let s2 = initialSentPromptsState(prevRows, 0);
    s2 = reconcileSentPrompts(s2, rowsWithOptimistic, prevRows, 1, false);
    const settledPlusSecondSend = [
      ...prevRows,
      row("user-7", "user", { promptId: "p42" }),
      row("local-p43", "user", {
        pending: true,
        delivery: { state: "sending", promptId: "p43", sessionId: "s1", sentAt: 2000 },
      }),
    ];
    s2 = reconcileSentPrompts(s2, settledPlusSecondSend, rowsWithOptimistic, 2, false);
    expect(s2.ids.has("user-7")).toBe(true);
    expect(s2.ids.has("local-p43")).toBe(true);
    expect(s2.pendingCount).toBe(0);

    // Real session switch clears sentPromptIds and unsettledCanonical.
    const switchedState = reconcileSentPrompts(state, [row("other-1", "user")], settledRows, 1, true);
    expect(switchedState.ids.size).toBe(0);
    expect(switchedState.unsettledCanonical.size).toBe(0);
  });

  test("nextOpenedState suppresses cold fade-in on session adoption, pending-only rows with live lines, and account-switch forks", () => {
    // 1. Session adoption from "" -> "s1" never sets cold: true.
    const fromEmpty: OpenedState = { shown: "", open: 0, cold: false, forkSwitching: false };
    const adopted = nextOpenedState(fromEmpty, {
      shownSessionId: "s1",
      drewKeptTail: false,
      chatRead: true,
      freshView: false,
      rows: [row("local-p1", "user", { pending: true }), row(LIVE_THINKING, "thinking")],
      forkSwitching: false,
    });
    expect(adopted.cold).toBe(false);

    // 2. Account-switch / model-switch fork (forkSwitching was true on prior chat) never sets cold: true.
    let state: OpenedState = { shown: "s1", open: 0, cold: false, forkSwitching: false };
    state = nextOpenedState(state, {
      shownSessionId: "s1",
      drewKeptTail: false,
      chatRead: true,
      freshView: false,
      rows: [row("u1", "user"), row("a1", "assistant")],
      forkSwitching: true,
    });
    expect(state.forkSwitching).toBe(true);
    const forked = nextOpenedState(state, {
      shownSessionId: "s2-fork",
      drewKeptTail: false,
      chatRead: true,
      freshView: false,
      rows: [row("u1", "user"), row("a1", "assistant")],
      forkSwitching: false,
    });
    expect(forked.cold).toBe(false);

    // 3. Pending prompt + DATE + running WORKED + LIVE_THINKING clears cold even if chatRead is true.
    const pendingRows = [
      row("date-p1", DATE),
      row("local-p1", "user", { pending: true }),
      row("worked-p1", WORKED, { turnPhase: "running" }),
      row(LIVE_THINKING, "thinking"),
    ];
    const cleared = nextOpenedState(
      { shown: "s2", open: 1, cold: true, forkSwitching: false },
      {
        shownSessionId: "s2",
        drewKeptTail: false,
        chatRead: true,
        freshView: false,
        rows: pendingRows,
        forkSwitching: false,
      },
    );
    expect(cleared.cold).toBe(false);

    // 4. Normal switch to another unread chat still sets cold: true.
    const normalSwitch = nextOpenedState(
      { shown: "s1", open: 0, cold: false, forkSwitching: false },
      {
        shownSessionId: "s3",
        drewKeptTail: false,
        chatRead: false,
        freshView: false,
        rows: [],
        forkSwitching: false,
      },
    );
    expect(normalSwitch.cold).toBe(true);
  });

  test("computeSendTopPlan honors prevState.released so streaming or tool-call expansion while scrolled up does not shrink room", () => {
    const rows = [row("u1", "user"), row("a1", "assistant"), row("u2", "user"), row("t1", "activity")];
    const sentPromptIds = new Set(["u2"]);
    const baseInput = {
      sendTop: true,
      sessionId: "s1",
      rows,
      sentPromptIds,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 0,
      origin: 0,
      baseBottomPadding: 100,
    };
    const initialMeasurements = [
      { start: 0, end: 200 },
      { start: 200, end: 400 },
      { start: 400, end: 460 },
      { start: 460, end: 500 },
    ];
    const initial = computeSendTopPlan({
      ...baseInput,
      measurements: initialMeasurements,
      prevState: { session: "s1", promptId: undefined, room: 0 },
    });
    expect(initial.room).toBe(544);

    // Reader scrolls up (released: true); then tool call expands by +300 px.
    const expandedMeasurements = [
      { start: 0, end: 200 },
      { start: 200, end: 400 },
      { start: 400, end: 460 },
      { start: 460, end: 800 },
    ];
    const whileReleased = computeSendTopPlan({
      ...baseInput,
      measurements: expandedMeasurements,
      prevState: { session: "s1", promptId: "u2", room: initial.room, released: true },
    });
    expect(whileReleased.room).toBe(544);

    // Part A: When the reader scrolls back down to bottom and re-engages follow (clearing released),
    // computeSendTopPlan immediately recomputes the updated room (244 instead of frozen 544) so
    // stale dead space is not kept forever and followOnAppend can re-enable once the turn fills the view.
    const refollowed = computeSendTopPlan({
      ...baseInput,
      measurements: expandedMeasurements,
      prevState: { session: "s1", promptId: "u2", room: initial.room },
    });
    expect(refollowed.room).toBe(244);

    // Part B: Optimistic local-<promptId> -> canonical user-<seq> settlement while scrolled up
    // preserves released: true and keeps room frozen via canonicalPromptId matching.
    const optimisticRows = [
      row("u1", "user"),
      row("a1", "assistant"),
      row("local-p42", "user", {
        pending: true,
        delivery: { state: "sending", promptId: "p42", sessionId: "s1", sentAt: 1000 },
      }),
      row("t1", "activity"),
    ];
    const optInitial = computeSendTopPlan({
      ...baseInput,
      rows: optimisticRows,
      sentPromptIds: new Set(["local-p42"]),
      measurements: initialMeasurements,
      prevState: { session: "s1", promptId: undefined, room: 0 },
    });
    expect(optInitial.promptId).toBe("local-p42");
    expect(optInitial.canonicalPromptId).toBe("p42");
    expect(optInitial.room).toBe(544);

    const settledRows = [
      row("u1", "user"),
      row("a1", "assistant"),
      row("user-7", "user", { promptId: "p42" }),
      row("t1", "activity"),
    ];
    const releasedPrev = {
      session: "s1",
      promptId: optInitial.promptId,
      canonicalPromptId: optInitial.canonicalPromptId,
      room: optInitial.room,
      released: true,
    };
    const settledWhileReleased = computeSendTopPlan({
      ...baseInput,
      rows: settledRows,
      sentPromptIds: new Set(["local-p42", "user-7"]),
      measurements: expandedMeasurements,
      prevState: releasedPrev,
    });
    expect(settledWhileReleased.promptId).toBe("user-7");
    expect(settledWhileReleased.canonicalPromptId).toBe("p42");
    expect(settledWhileReleased.room).toBe(544);
    expect(
      isSameSendTopPrompt(releasedPrev, settledWhileReleased.promptId, settledWhileReleased.canonicalPromptId),
    ).toBe(true);

    // A new prompt starts fresh even if the previous prompt was released.
    const nextRows = [...rows, row("u3", "user"), row(LIVE_THINKING, "thinking")];
    const nextPlan = computeSendTopPlan({
      ...baseInput,
      rows: nextRows,
      sentPromptIds: new Set(["u2", "u3"]),
      measurements: [...expandedMeasurements, { start: 800, end: 860 }, { start: 860, end: 900 }],
      prevState: { session: "s1", promptId: "u2", room: initial.room, released: true },
    });
    expect(nextPlan.promptId).toBe("u3");
    expect(nextPlan.room).toBe(544);
  });

  test("computeSendTopPlan subtracts origin and computeFootRoom enforces footRoom/sendTopRoom mutual exclusion", () => {
    // 1. Short foot-seated chat with [DATE, USER, THINKING] and footRoom = 400 (origin = 400):
    // promptItem.start is 400, so subtracting origin gives 0 <= PEEK*2 -> sendTopRoom stays 0.
    const shortRows = [row("d1", DATE), row("u1", "user"), row(LIVE_THINKING, "thinking")];
    const shortMeasurements = [
      { start: 400, end: 400 },
      { start: 400, end: 460 },
      { start: 460, end: 500 },
    ];
    const shortPlan = computeSendTopPlan({
      sendTop: true,
      sessionId: "s1",
      rows: shortRows,
      sentPromptIds: new Set(["u1"]),
      measurements: shortMeasurements,
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 0,
      origin: 400,
      baseBottomPadding: 100,
      prevState: { session: "s1", promptId: undefined, room: 0 },
    });
    expect(shortPlan.room).toBe(0);

    // 2. When olderRoomPx = 2000 (origin = 2000) and prompt is near top of loaded rows (offset <= PEEK*2):
    const olderPlan = computeSendTopPlan({
      sendTop: true,
      sessionId: "s1",
      rows: [row("u0", "user"), row("u1", "user"), row(LIVE_THINKING, "thinking")],
      sentPromptIds: new Set(["u1"]),
      measurements: [
        { start: 2000, end: 2080 },
        { start: 2080, end: 2140 },
        { start: 2140, end: 2180 },
      ],
      canLoadNewer: false,
      boxHeight: 800,
      topInset: 0,
      contentStart: 0,
      origin: 2000,
      baseBottomPadding: 100,
      prevState: { session: "s1", promptId: undefined, room: 0 },
    });
    expect(80).toBeLessThanOrEqual(SCROLL_PREVIOUS_ITEM_PEEK * 2);
    expect(olderPlan.room).toBe(0);

    // 3. footRoom and sendTopRoom can never coexist (> 0 simultaneously).
    expect(
      computeFootRoom({
        shouldSeatAtFoot: true,
        sendTopRoom: 0,
        boxHeight: 800,
        rowCount: 3,
        rawContentHeight: 400,
      }),
    ).toBe(400);
    expect(
      computeFootRoom({
        shouldSeatAtFoot: true,
        sendTopRoom: 544,
        boxHeight: 800,
        rowCount: 3,
        rawContentHeight: 400,
      }),
    ).toBe(0);
    // Even with a frozen footHoldRoom, sendTopRoom > 0 forces footRoom to 0.
    expect(
      computeFootRoom({
        shouldSeatAtFoot: true,
        sendTopRoom: 200,
        boxHeight: 800,
        rowCount: 3,
        rawContentHeight: 400,
        footHoldRoom: 400,
      }),
    ).toBe(0);
  });

  test("computeLiveTailRoom subtracts holdOffset from lastItemEnd to match liveTailFloor DOM coordinates", () => {
    // Visual last row bottom is lastItemEnd - holdOffset = 1500 - 300 = 1200; plus baseBottomPadding (100) = 1300.
    // With liveTailFloor = 1600, compensating room must be 300 (not 0 from raw 1500 + 100 = 1600).
    expect(
      computeLiveTailRoom({
        liveTailFloor: 1600,
        lastItemEnd: 1500,
        holdOffset: 300,
        baseBottomPadding: 100,
        sendTopRoom: 0,
      }),
    ).toBe(300);

    // Negative holdOffset shifts visual end downward: 1500 - (-200) + 100 = 1800 >= 1600 -> 0 room.
    expect(
      computeLiveTailRoom({
        liveTailFloor: 1600,
        lastItemEnd: 1500,
        holdOffset: -200,
        baseBottomPadding: 100,
        sendTopRoom: 0,
      }),
    ).toBe(0);

    // Yields to sendTopRoom when sendTopRoom > 0.
    expect(
      computeLiveTailRoom({
        liveTailFloor: 1600,
        lastItemEnd: 1500,
        holdOffset: 300,
        baseBottomPadding: 100,
        sendTopRoom: 250,
      }),
    ).toBe(0);
  });

  test("reconcileClampedScrollTop syncs to real DOM scrollTop on shrink clamp without false-clamping when totalSize underestimates scrollHeight", () => {
    // Real clamp: paddingEnd shrank so domScrollHeight = 1900 (domMaxTop = 1100), browser clamped domScrollTop to 1100.
    expect(
      reconcileClampedScrollTop({
        lastScrollTop: 1400,
        domScrollTop: 1100,
        domScrollHeight: 1900,
        totalSize: 1900,
        placedTotalHeight: 1900,
        viewHeight: 800,
      }),
    ).toBe(1100);

    // Temporary underestimate: totalSize/placedTotalHeight dipped to 1900 while real DOM scrollHeight is still 2300
    // and domScrollTop is still 1400 -> must NOT overwrite lastScrollTopRef or desync virtualizer.
    expect(
      reconcileClampedScrollTop({
        lastScrollTop: 1400,
        domScrollTop: 1400,
        domScrollHeight: 2300,
        totalSize: 1900,
        placedTotalHeight: 1900,
        viewHeight: 800,
      }),
    ).toBeUndefined();

    // User scrolled up to 1200 while realMaxTop is 1500 (not a bottom clamp) -> do not intercept.
    expect(
      reconcileClampedScrollTop({
        lastScrollTop: 1400,
        domScrollTop: 1200,
        domScrollHeight: 2300,
        totalSize: 2300,
        placedTotalHeight: 2300,
        viewHeight: 800,
      }),
    ).toBeUndefined();

    // Content shorter than viewport clamped domScrollTop to 0 -> syncs to 0.
    expect(
      reconcileClampedScrollTop({
        lastScrollTop: 200,
        domScrollTop: 0,
        domScrollHeight: 500,
        totalSize: 500,
        placedTotalHeight: 500,
        viewHeight: 800,
      }),
    ).toBe(0);
  });
});

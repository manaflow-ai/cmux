import { describe, expect, test } from "bun:test";
import { type VirtualItem } from "@tanstack/react-virtual";
import { type AcpmuxRow } from "../model";
import { LIVE_THINKING, THINKING, WORKED } from "../conversation/turns";
import {
  StackRoomTracker,
  TailRoomTracker,
  geometryFromMeasurements,
  isLiveLineRow,
  promptLandedInRows,
  snapshotGeometryFromMeasurements,
} from "./tanStackRooms";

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
});

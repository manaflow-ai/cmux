import type { VirtualItem } from "@tanstack/react-virtual";
import { type NewerReserve, newerReserve } from "../conversation/newerReserve";
import type { AcpmuxRow } from "../model";
import { pageScrollQuiet } from "../scrollQuiet";
import type { ScrollAnchor } from "../transcript/scrollAnchors";
import {
  type OlderRoom,
  OLDER_KEEP_ROOM_VIEWPORTS,
  OLDER_LATE_VIEWPORTS,
  mayGiveRoom,
  olderRoom,
} from "./listOlderRoom";

type ReservePlanMeta = {
  sessionId: string | undefined;
  firstId: string | undefined;
  length: number;
  loadsOlder: boolean;
  loadsNewer: boolean;
  earlier: number | undefined;
  promptCount: number | undefined;
  boxHeight: number;
  rowWidth: number;
  footRoom: number;
  dragging: boolean;
  scrolling: boolean;
  pinTop: number;
};

export type ReservePlan = {
  sessionId: string | undefined;
  older: number;
  newer: number;
  olderState: OlderRoom | undefined;
  newerState: NewerReserve | undefined;
  prevRows: { sessionId: string | undefined; rows: readonly AcpmuxRow[]; tops: Float64Array } | undefined;
  meta: ReservePlanMeta | null;
  bareContent: number;
  bareRowsHeight: number;
  firstGap: number;
  boxHeight: number;
};

export type ReservePlanInput = {
  sessionId: string | undefined;
  rows: readonly AcpmuxRow[];
  firstGap: number;
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
  estimateTotalHeight: number;
  contentStart: number;
  baseBottomPadding: number;
  footRoom: number;
  boxHeight: number;
  rowWidth: number;
  loadsOlder: boolean;
  canLoadNewer: boolean;
  earlierCount: number | undefined;
  promptCount: number | undefined;
  openAt: ScrollAnchor | null | undefined;
  pendingScroll: boolean;
  /// Invalidation counter bumped on rare transitions of `dragging`, `under` (givesRoom), or
  /// measured-above-pin heights so React Compiler's memo cache always re-runs `plan()`.
  tick?: number;
  rowIndexOf: (rows: readonly AcpmuxRow[], rowId: string) => number | undefined;
};

/// Computes `olderRoom` and `newerReserve` synchronously before `useChatVirtualizer` runs so cold
/// opens and prepended history apply `rows` and `paddingStart` in one single commit (no Commit 1->2
/// top-row remount thrash and no two-commit clamp double-subtraction teleport). Held in state like
/// `ListEstimator`; `plan()` is pure during render and `commit()` adopts the committed frame in
/// `useLayoutEffect`.
export class ReservePlanner {
  private sessionId: string | undefined;
  private olderState: OlderRoom | undefined;
  private newerState: NewerReserve | undefined;
  private prevRows: { sessionId: string | undefined; rows: readonly AcpmuxRow[]; tops: Float64Array } | undefined;
  private meta: ReservePlanMeta | null = null;
  private measuredById = new Map<string, number>();
  private measuredVersion = 0;
  private lastPlanMeasuredVersion = -1;
  private measuredSession: string | undefined;
  private measuredWidth = 0;
  private dragging = false;
  private scrolling = false;
  private under: number | undefined;
  private lastBareContent = 0;
  private lastBareRowsHeight = 0;
  private lastFirstGap = 0;
  private lastBoxHeight = 0;

  reset(sessionId: string | undefined): void {
    this.sessionId = sessionId;
    this.olderState = undefined;
    this.newerState = undefined;
    this.prevRows = undefined;
    this.meta = null;
    this.scrolling = false;
    this.under = undefined;
    this.lastBareContent = 0;
    this.lastBareRowsHeight = 0;
    this.lastFirstGap = 0;
    this.lastBoxHeight = 0;
    if (this.measuredSession !== sessionId) {
      this.measuredById.clear();
      this.measuredVersion += 1;
      this.measuredSession = sessionId;
    }
  }

  /// Updates scrollbar-thumb drag state; returns `true` when `plan()` must re-run (reserve active or deferred).
  setDragging(dragging: boolean): boolean {
    if (this.dragging === dragging) return false;
    this.dragging = dragging;
    return (this.olderState?.room ?? 0) > 0.5 || this.olderState?.reserve?.deferred === true;
  }

  /// Updates active-scroll state; returns `true` when scrolling settles with a deferred reserve
  /// refinement or a pending `givesRoom` transition on a short tail.
  setScrolling(scrolling: boolean): boolean {
    if (this.scrolling === scrolling) return false;
    this.scrolling = scrolling;
    if (scrolling) return false;
    if (this.olderState?.reserve?.deferred === true) return true;
    return this.noteUnder(this.under);
  }

  /// Records how far the viewport top lies below the first loaded row; returns `true` only when a
  /// short tail crosses into `givesRoom` territory and needs `plan()` to drop `olderRoom`.
  noteUnder(under: number | undefined): boolean {
    this.under = under;
    if (
      !this.dragging &&
      !this.scrolling &&
      !(pageScrollQuiet()?.scrolling() ?? false) &&
      under !== undefined &&
      this.olderState !== undefined &&
      this.olderState.room > 0.5 &&
      this.lastBoxHeight > 0 &&
      this.lastBareContent < this.lastBoxHeight * OLDER_KEEP_ROOM_VIEWPORTS &&
      under < this.lastBoxHeight * OLDER_LATE_VIEWPORTS
    ) {
      return true;
    }
    return false;
  }

  /// Clears cached DOM row sizes on width/look remeasure; returns `true` if any entries existed.
  clearMeasured(): boolean {
    const had = this.measuredById.size > 0;
    this.measuredById.clear();
    if (had) this.measuredVersion += 1;
    return had;
  }

  plan(input: ReservePlanInput): ReservePlan {
    const {
      sessionId,
      rows,
      firstGap,
      estimateHeights,
      estimateGaps,
      estimateTotalHeight,
      contentStart,
      baseBottomPadding,
      footRoom,
      boxHeight,
      rowWidth,
      loadsOlder,
      canLoadNewer,
      earlierCount,
      promptCount,
      openAt,
      pendingScroll,
      rowIndexOf,
    } = input;
    const count = rows.length;
    if (count === 0) {
      return {
        sessionId,
        older: 0,
        newer: 0,
        olderState: undefined,
        newerState: undefined,
        prevRows: undefined,
        meta: null,
        bareContent: 0,
        bareRowsHeight: 0,
        firstGap: 0,
        boxHeight,
      };
    }
    const same = this.sessionId === sessionId;
    const existingOlder = same ? this.olderState : undefined;
    const existingNewer = same ? this.newerState : undefined;
    const prevMeta = same ? this.meta : null;
    const measured =
      same && this.measuredSession === sessionId && this.measuredWidth === rowWidth ? this.measuredById : undefined;

    // Fast-path O(1): whole chats with no older/newer reserve skip allocating Float64Array(N) on every token.
    if (!loadsOlder && !canLoadNewer && (existingOlder?.room ?? 0) === 0 && (existingNewer?.room ?? 0) === 0) {
      const bareContent = contentStart + estimateTotalHeight + baseBottomPadding;
      const nextNewer = newerReserve(existingNewer, {
        sessionId,
        height: contentStart + footRoom + estimateTotalHeight + baseBottomPadding,
        canLoadNewer: false,
      });
      return {
        sessionId,
        older: 0,
        newer: nextNewer.room,
        olderState: undefined,
        newerState: nextNewer,
        prevRows: undefined,
        meta: null,
        bareContent,
        bareRowsHeight: estimateTotalHeight,
        firstGap,
        boxHeight,
      };
    }

    const pureScrollUnchanged =
      same &&
      this.prevRows !== undefined &&
      this.prevRows.sessionId === sessionId &&
      this.prevRows.rows === rows &&
      this.lastPlanMeasuredVersion === this.measuredVersion &&
      this.lastFirstGap === firstGap &&
      this.measuredSession === sessionId &&
      this.measuredWidth === rowWidth;

    // Fast-path O(1): once `olderRoom` has been given up for the current first row (`gone === rows[0].id`),
    // `olderRoom()` returns `existingOlder` directly without reading `tops`, provided `bareRowsHeight`
    // is exact (no measured overrides yet, or same rows + measuredVersion as last committed plan).
    if (
      loadsOlder &&
      !canLoadNewer &&
      existingOlder?.gone !== undefined &&
      existingOlder.gone === rows[0]?.id &&
      (measured === undefined || measured.size === 0 || pureScrollUnchanged)
    ) {
      const fastBareRowsHeight = pureScrollUnchanged ? this.lastBareRowsHeight : firstGap + estimateTotalHeight;
      const bareContent = contentStart + fastBareRowsHeight + baseBottomPadding;
      const nextNewer = newerReserve(existingNewer, {
        sessionId,
        height: contentStart + footRoom + fastBareRowsHeight + baseBottomPadding,
        canLoadNewer: false,
      });
      return {
        sessionId,
        older: existingOlder.room,
        newer: nextNewer.room,
        olderState: existingOlder,
        newerState: nextNewer,
        prevRows: this.prevRows,
        meta: null,
        bareContent,
        bareRowsHeight: fastBareRowsHeight,
        firstGap,
        boxHeight,
      };
    }

    const sizeAt = (index: number): number => {
      const row = rows[index]!;
      const override = measured?.get(row.id);
      if (override !== undefined) return override;
      return (
        (index < estimateHeights.length ? estimateHeights[index]! : 56) +
        (index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0)
      );
    };

    // Fast-path O(<=64): tail-only streamed tokens on a long chat do not alter `olderRoom` when row count,
    // top row, counts, viewport, and pin top are unchanged (pin is always among the first 64 rows).
    const existingPin = existingOlder?.reserve;
    const pinIdx = existingPin && rows[existingPin.pinIndex]?.id === existingPin.pinId ? existingPin.pinIndex : -1;
    let fastPinTop = -1;
    if (pinIdx >= 0 && pinIdx < 64) {
      let sum = firstGap;
      for (let i = 0; i < pinIdx; i += 1) sum += sizeAt(i);
      fastPinTop = Math.round(sum * 10);
    }
    const fastRowsHeight = pureScrollUnchanged ? this.lastBareRowsHeight : estimateTotalHeight;
    const o1ContentWithRoom = contentStart + (existingOlder?.room ?? 0) + fastRowsHeight + baseBottomPadding;
    const activeScrolling = this.scrolling || (pageScrollQuiet()?.scrolling() ?? false);
    const meta: ReservePlanMeta = {
      sessionId,
      firstId: rows[0]?.id,
      length: count,
      loadsOlder,
      loadsNewer: canLoadNewer,
      earlier: earlierCount,
      promptCount,
      boxHeight,
      rowWidth,
      footRoom,
      dragging: this.dragging,
      scrolling: activeScrolling,
      pinTop: fastPinTop,
    };
    if (
      !canLoadNewer &&
      count > 2 &&
      existingOlder !== undefined &&
      existingNewer !== undefined &&
      (fastPinTop >= 0 || pureScrollUnchanged) &&
      !mayGiveRoom(existingOlder, o1ContentWithRoom, boxHeight) &&
      prevMeta !== null &&
      prevMeta.sessionId === meta.sessionId &&
      prevMeta.firstId === meta.firstId &&
      prevMeta.length === meta.length &&
      prevMeta.loadsOlder === meta.loadsOlder &&
      prevMeta.loadsNewer === meta.loadsNewer &&
      prevMeta.earlier === meta.earlier &&
      prevMeta.promptCount === meta.promptCount &&
      prevMeta.boxHeight === meta.boxHeight &&
      prevMeta.rowWidth === meta.rowWidth &&
      prevMeta.footRoom === meta.footRoom &&
      prevMeta.dragging === meta.dragging &&
      prevMeta.scrolling === meta.scrolling &&
      (pureScrollUnchanged || prevMeta.pinTop === meta.pinTop)
    ) {
      const nextOlder = existingPin
        ? { ...existingOlder, reserve: { ...existingPin, height: existingPin.room + fastRowsHeight } }
        : existingOlder;
      const nextNewer = newerReserve(existingNewer, {
        sessionId,
        height: contentStart + Math.max(nextOlder.room, footRoom) + fastRowsHeight + baseBottomPadding,
        canLoadNewer: false,
      });
      return {
        sessionId,
        older: nextOlder.room,
        newer: nextNewer.room,
        olderState: nextOlder,
        newerState: nextNewer,
        prevRows: this.prevRows,
        meta: prevMeta,
        bareContent: contentStart + fastRowsHeight + baseBottomPadding,
        bareRowsHeight: fastRowsHeight,
        firstGap,
        boxHeight,
      };
    }

    const tops = new Float64Array(count);
    let running = firstGap;
    for (let i = 0; i < count; i += 1) {
      tops[i] = running;
      running += sizeAt(i);
    }
    const bareRowsHeight = running;
    const bareGeometry = { topAt: (index: number) => (index >= 0 && index < count ? tops[index]! : bareRowsHeight) };
    const prev = same ? this.prevRows : undefined;
    const before =
      prev && prev.sessionId === sessionId
        ? {
            rows: prev.rows,
            geometry: {
              topAt: (index: number) => (index >= 0 && index < prev.tops.length ? prev.tops[index]! : 0),
            },
          }
        : undefined;
    const bareContent = contentStart + bareRowsHeight + baseBottomPadding;
    let under: number;
    if (pendingScroll || !same || this.under === undefined) {
      if (openAt) {
        const idx = rowIndexOf(rows, openAt.rowId);
        under = idx !== undefined ? Math.max(0, tops[idx]! + openAt.offset) : Math.max(0, bareContent - boxHeight);
      } else {
        under = Math.max(0, bareContent - boxHeight);
      }
    } else {
      under = Math.max(0, this.under);
    }
    const nextOlder = olderRoom(existingOlder, {
      sessionId,
      rows,
      geometry: bareGeometry,
      rowsHeight: bareRowsHeight,
      loadsOlder,
      loadsNewer: canLoadNewer,
      earlier: earlierCount,
      promptCount,
      before,
      rose: 0,
      dragging: this.dragging,
      scrolling: activeScrolling,
      viewHeight: boxHeight,
      content: bareContent,
      under,
    });
    const placedHeight = contentStart + Math.max(nextOlder.room, footRoom) + bareRowsHeight + baseBottomPadding;
    const nextNewer = newerReserve(existingNewer, {
      sessionId,
      height: placedHeight,
      canLoadNewer,
    });
    const nextPin = nextOlder.reserve;
    const nextPinTop =
      nextPin && nextPin.pinIndex >= 0 && nextPin.pinIndex < count && rows[nextPin.pinIndex]?.id === nextPin.pinId
        ? Math.round(tops[nextPin.pinIndex]! * 10)
        : -1;
    return {
      sessionId,
      older: nextOlder.room,
      newer: nextNewer.room,
      olderState: nextOlder,
      newerState: nextNewer,
      prevRows: { sessionId, rows, tops },
      meta: { ...meta, pinTop: nextPinTop },
      bareContent,
      bareRowsHeight,
      firstGap,
      boxHeight,
    };
  }

  /// Adopts the committed plan and syncs mounted DOM row sizes; returns `true` when a row at or
  /// above the reserve pin changed measured height while an `olderRoom` reserve is active.
  commit(
    plan: ReservePlan,
    virtualItems: readonly VirtualItem[],
    rows: readonly AcpmuxRow[],
    estimateHeights: Float64Array,
    estimateGaps: Float64Array,
    rowWidth: number,
  ): boolean {
    this.sessionId = plan.sessionId;
    this.olderState = plan.olderState;
    this.newerState = plan.newerState;
    this.prevRows = plan.prevRows;
    this.meta = plan.meta;
    this.lastBareContent = plan.bareContent;
    this.lastBareRowsHeight = plan.bareRowsHeight;
    this.lastFirstGap = plan.firstGap;
    this.lastBoxHeight = plan.boxHeight;
    this.lastPlanMeasuredVersion = this.measuredVersion;
    if (this.measuredSession !== plan.sessionId || this.measuredWidth !== rowWidth) {
      this.measuredById.clear();
      this.measuredVersion += 1;
      this.measuredSession = plan.sessionId;
      this.measuredWidth = rowWidth;
    }
    const pinIdx = plan.olderState?.reserve?.pinIndex ?? -1;
    let changedAbovePin = false;
    for (const item of virtualItems) {
      const row = rows[item.index];
      if (!row) continue;
      const est =
        (item.index < estimateHeights.length ? estimateHeights[item.index]! : 56) +
        (item.index + 1 < estimateGaps.length ? estimateGaps[item.index + 1]! : 0);
      const prevMeasured = this.measuredById.get(row.id);
      if (Math.abs(item.size - est) > 0.5) {
        if (prevMeasured === undefined || Math.abs(prevMeasured - item.size) > 0.5) {
          this.measuredById.set(row.id, item.size);
          this.measuredVersion += 1;
          if (pinIdx >= 0 && item.index <= pinIdx) changedAbovePin = true;
        }
      } else if (prevMeasured !== undefined) {
        this.measuredById.delete(row.id);
        this.measuredVersion += 1;
        if (pinIdx >= 0 && item.index <= pinIdx) changedAbovePin = true;
      }
    }
    const limit = Math.max(rows.length * 2, 1024);
    if (this.measuredById.size > limit) {
      const live = new Set<string>();
      for (let i = 0; i < rows.length; i += 1) live.add(rows[i]!.id);
      for (const id of this.measuredById.keys()) if (!live.has(id)) this.measuredById.delete(id);
    }
    return plan.older > 0.5 && changedAbovePin;
  }
}

// Pure render/commit room trackers for TanStackTranscript: bridges the shared stack-room
// (listStackRoom.ts: cleared composer lines on send, dequeued queue cards, tray/notice holds,
// scrolled-up room freeze) and running-turn tail-room (listTailRoom.ts: auto-folding thoughts,
// collapsing tool steps, shrinking live lines) rules without mutating committed state during render.

import { type VirtualItem } from "@tanstack/react-virtual";
import { type LayoutGeometry } from "../conversationGeometry";
import { type AcpmuxRow, isLineRow } from "../model";
import { DATE, LIVE_THINKING, THINKING, WORKED, WORKING } from "../conversation/turns";
import { newestPromptIndex } from "../transcript/arrivals";
import { indexOfId } from "./listPlacement";
import {
  type PlacedRows,
  SEND_WINDOW_MS,
  type StackBase,
  type StackParts,
  type StackRoom,
  grewInView,
  promptCame,
  stackBlankGiven,
  stackRoomFor,
  stackTaken,
  stackToggled,
  stackTrayGiven,
} from "./listStackRoom";
import { type TailRoom, type TailRows, tailRoomFor } from "./listTailRoom";
import { canonicalPromptId } from "./useSentPrompts";

/// Whether `row` is the running turn's live line at the transcript's end (listEngine.ts `isLiveLine`).
export function isLiveLineRow(row: AcpmuxRow): boolean {
  return row.id === LIVE_THINKING || row.kind === THINKING || row.kind === WORKING || row.below === true;
}

/// Whether `promptId` has landed as a user row in the transcript tail (listEngine.ts `promptLanded`).
export function promptLandedInRows(rows: readonly AcpmuxRow[], promptId: string): boolean {
  const local = `local-${promptId}`;
  for (let index = rows.length - 1; index >= Math.max(0, rows.length - 24); index -= 1) {
    const row = rows[index]!;
    if (row.kind !== "user" || isLineRow(row)) continue;
    if (row.id === local || row.id === promptId || row.promptId === promptId) return true;
  }
  return false;
}

/// Estimate span from `fromIndex` to the last row (heights + inter-row gaps), O(rows from anchor to end).
function estimateTailSpan(heights: Float64Array, gaps: Float64Array, fromIndex: number, count: number): number {
  let sum = 0;
  for (let i = fromIndex; i < count; i += 1) {
    sum += heights[i] ?? 56;
    if (i > fromIndex) sum += gaps[i] ?? 0;
  }
  return sum;
}

const ANCHOR_WINDOW = 24;

type CommittedAnchor = {
  id: string;
  hint: number;
  estimateSpan: number;
};

export type StackPlanInput = {
  session: string;
  tookSession: boolean;
  space: number;
  tray: number;
  notice: number;
  copy: number;
  card: number;
  queuedKey: string;
  rows: readonly AcpmuxRow[];
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
  follows: boolean;
  running: boolean;
  restExtra: number;
  now?: number;
  sends: number;
  withdrawnKey: string;
  /// Measured growth in view (`grewInView`), when available from `virtualizer.measurementsCache`.
  /// When omitted, falls back to `growHint` (when its commit gen matches) or estimated tail span change.
  rowsGrew?: number;
  growHint?: { gen: number; grew: number } | null;
  /// Monotonic tick from component state so React Compiler invalidates memoized `plan()` results
  /// when imperative tracker methods (`setToggled`, `giveTray`, `takeAll`, `giveBlank`) or timers fire.
  tick?: number;
};

function splitKeys(key: string): readonly string[] {
  return key ? key.split("\0") : [];
}

function partsOf(input: Pick<StackPlanInput, "space" | "tray" | "notice" | "copy" | "card" | "queuedKey">): StackParts {
  return {
    space: input.space,
    tray: input.tray,
    notice: input.notice,
    copy: input.copy,
    card: input.card,
    queued: splitKeys(input.queuedKey),
  };
}

/// Pure-plan / effect-commit wrapper around `stackRoomFor` so React strict/concurrent re-renders
/// always read the same committed baseline until the commit lands in `useLayoutEffect`.
export class StackRoomTracker {
  private session: string | undefined;
  private base: StackBase | undefined;
  private parts: StackParts | undefined;
  private rows: readonly AcpmuxRow[] = [];
  private anchor: CommittedAnchor | undefined;
  private prevPlaced: (PlacedRows & { viewTop: number }) | undefined;
  private gen = 0;
  private readonly clock: () => number;

  constructor(clock: () => number = () => performance.now()) {
    this.clock = clock;
  }

  /// Exact measured growth of the rows in/below the viewport since the last commit (`grewInView`),
  /// tagged with the committed generation so callers never read a zero-arg getter during render.
  measuredGrowth(
    session: string,
    tookSession: boolean,
    rows: readonly AcpmuxRow[],
    geometry: LayoutGeometry,
  ): { gen: number; grew: number } {
    const sameSession = this.session === session || (tookSession && this.session === "");
    const before = sameSession ? this.prevPlaced : undefined;
    const grew = before ? grewInView(before, { rows, geometry, end: geometry.totalHeight }) : 0;
    return { gen: this.gen, grew };
  }

  plan(input: StackPlanInput): StackRoom {
    const sameSession = this.session === input.session || (input.tookSession && this.session === "");
    const base = sameSession ? this.base : undefined;
    const prevRows = sameSession ? this.rows : [];
    const anchor = sameSession ? this.anchor : undefined;

    let rowsGrew = 0;
    if (input.rowsGrew !== undefined) {
      rowsGrew = input.rowsGrew;
    } else if (input.growHint && input.growHint.gen === this.gen) {
      rowsGrew = input.growHint.grew;
    } else if (anchor && input.rows !== prevRows && input.rows.length > 0) {
      const at = indexOfId(input.rows, anchor.id, anchor.hint);
      if (at >= 0) {
        const nextSpan = estimateTailSpan(input.estimateHeights, input.estimateGaps, at, input.rows.length);
        rowsGrew = nextSpan - anchor.estimateSpan;
      }
    }

    const last = input.rows.at(-1);
    const withdrawnList = splitKeys(input.withdrawnKey);
    const now = input.now ?? this.clock();
    const rawNext = stackRoomFor(base, partsOf(input), {
      follows: input.follows,
      running: input.running,
      lineLast: last !== undefined && isLiveLineRow(last),
      rowsGrew,
      restExtra: input.restExtra,
      now,
      sends: input.sends,
      promptCame: prevRows.length > 0 && prevRows !== input.rows && promptCame(prevRows, input.rows),
      landed: (id) => promptLandedInRows(input.rows, id),
      withdrawn: (id) => withdrawnList.includes(id),
    });
    // On a fresh chat mounting with its first send already counted (`sends > 0`), open the send
    // window immediately so the composer collapse arriving on the next frame still holds room.
    const next = !base && input.sends > 0 ? { ...rawNext, sendUntil: now + SEND_WINDOW_MS } : rawNext;
    // Subpixel rounding between `.acpmux-dock` and `.acpmux-composer-box` (e.g. 22.8 vs 22.75 px)
    // can differ by < 1 px when `cleared` or `sent` holds the collapsed height; snap to the committed
    // reach so `Math.ceil(reach + restExtra)` never steps by 1 px and triggers a spurious glide.
    if (
      (next.cleared > 0 || next.sent > 0) &&
      base?.reach !== undefined &&
      next.reach !== undefined &&
      Math.abs(next.reach - base.reach) < 1
    ) {
      return { ...next, reach: base.reach };
    }
    return next;
  }

  commit(
    session: string,
    room: StackRoom,
    space: number,
    tray: number,
    notice: number,
    copy: number,
    card: number,
    queuedKey: string,
    rows: readonly AcpmuxRow[],
    estimateHeights: Float64Array,
    estimateGaps: Float64Array,
    placed?: PlacedRows & { viewTop: number },
  ): void {
    this.gen += 1;
    this.session = session;
    this.base = room;
    this.parts = { space, tray, notice, copy, card, queued: splitKeys(queuedKey) };
    this.rows = rows;
    this.prevPlaced = placed;
    if (rows.length > 0) {
      const start = Math.max(0, rows.length - ANCHOR_WINDOW);
      this.anchor = {
        id: rows[start]!.id,
        hint: start,
        estimateSpan: estimateTailSpan(estimateHeights, estimateGaps, start, rows.length),
      };
    } else {
      this.anchor = undefined;
    }
  }

  setToggled(on: boolean): boolean {
    if (!this.base || this.base.toggled === on) return false;
    // A toggle the room still holds something of stays: its fold is under way (listEngine.ts `trayToggled`).
    if (!on && this.parts && Math.abs(this.parts.tray - this.base.tray) >= 0.5) return false;
    const next = stackToggled(this.base, on);
    if (next === this.base) return false;
    this.base = next;
    return true;
  }

  giveTray(): boolean {
    if (!this.base || !this.parts) return false;
    const next = stackTrayGiven(this.base, this.parts);
    if (next === this.base) return false;
    this.base = next;
    return true;
  }

  takeAll(): boolean {
    if (!this.base || !this.parts) return false;
    const next = stackTaken(this.base, this.parts);
    if (next === this.base) return false;
    this.base = next;
    return true;
  }

  giveBlank(running = false): boolean {
    if (!this.base || !this.parts) return false;
    const next = stackBlankGiven(this.base, this.parts, { now: this.clock(), running });
    if (next === this.base) return false;
    this.base = next;
    return true;
  }

  reset(session: string): void {
    this.gen += 1;
    this.session = session;
    this.base = undefined;
    this.parts = undefined;
    this.rows = [];
    this.anchor = undefined;
    this.prevPlaced = undefined;
  }
}

/// Lightweight O(1)-lookup geometry over TanStack Virtual's `measurementsCache`, independent of
/// `paddingStart` / `paddingEnd` / `origin` / `holdOffset`.
export function geometryFromMeasurements(
  count: number,
  measurements: readonly VirtualItem[],
  estimateHeights: Float64Array,
  estimateGaps: Float64Array,
  shift: number,
): LayoutGeometry {
  const topAt = (index: number): number => {
    if (index < 0) return 0;
    if (index >= count) {
      if (count === 0) return 0;
      const last = count - 1;
      const m = last < measurements.length ? measurements[last] : undefined;
      return m ? m.end - shift : 0;
    }
    const m = index < measurements.length ? measurements[index] : undefined;
    return m ? m.start - shift : 0;
  };
  const heightAt = (index: number): number => {
    if (index < 0 || index >= count) return 0;
    const gapBelow = index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0;
    const m = index < measurements.length ? measurements[index] : undefined;
    if (m) return Math.max(0, m.size - gapBelow);
    return index < estimateHeights.length ? estimateHeights[index]! : 56;
  };
  const totalHeight = count > 0 ? topAt(count - 1) + heightAt(count - 1) : 0;
  return {
    count,
    totalHeight,
    topAt,
    heightAt,
    gapAt: (index: number) => (index >= 0 && index < estimateGaps.length ? estimateGaps[index]! : 0),
    upperBoundTop: (target: number) => {
      let lo = 0;
      let hi = count;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (topAt(mid) <= target) lo = mid + 1;
        else hi = mid;
      }
      return lo;
    },
    scan: () => {},
  };
}

type GeometrySlice = {
  start: number;
  end: number;
  tops: Float64Array;
  heights: Float64Array;
  gaps: Float64Array;
};

type SnapshotCacheEntry = {
  rows: readonly AcpmuxRow[];
  measurements: readonly VirtualItem[];
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
  shift: number;
  viewTop: number;
  result: LayoutGeometry;
};

// Same-turn 1-entry cache cleared via microtask: `TanStackTranscript` calls
// `snapshotGeometryFromMeasurements` back-to-back in the same `useLayoutEffect` for
// `stackTracker.commit` and `tailTracker.commit` with identical inputs; clearing in
// `queueMicrotask` ensures subsequent ResizeObserver mutations never see a stale cache.
let sameTurnSnapshotCache: SnapshotCacheEntry | undefined;

const SNAPSHOT_VIEW_BEFORE = 8;
const SNAPSHOT_VIEW_AFTER = 32;
const SNAPSHOT_PROMPT_BEFORE = 4;
const SNAPSHOT_PROMPT_AFTER = 12;
const SNAPSHOT_TAIL_ROWS = 80;

function mergeSnapshotWindows(windows: [number, number][]): [number, number][] {
  windows.sort((a, b) => a[0] - b[0]);
  const merged: [number, number][] = [];
  for (const [start, end] of windows) {
    if (start >= end) continue;
    const prev = merged.at(-1);
    if (prev && start <= prev[1]) prev[1] = Math.max(prev[1], end);
    else merged.push([start, end]);
  }
  return merged;
}

/// Bounded O(1) snapshot of `geometryFromMeasurements` into owned `Float64Array`s so committed
/// `before` baselines stay immutable when `@tanstack/virtual-core` mutates its single-lane `flat`
/// buffer in place on subsequent row resizes. Captures only the narrow windows read by
/// `grewInView`, `tailRoomFor`, and `boxesGave` (view, newest prompt, and tail <= 136 rows total),
/// avoiding O(N) allocations on every scroll commit when scrolled near the top of long chats.
export function snapshotGeometryFromMeasurements(
  rows: readonly AcpmuxRow[],
  measurements: readonly VirtualItem[],
  estimateHeights: Float64Array,
  estimateGaps: Float64Array,
  shift: number,
  viewTop: number,
): LayoutGeometry {
  const cached = sameTurnSnapshotCache;
  if (
    cached &&
    cached.rows === rows &&
    cached.measurements === measurements &&
    cached.estimateHeights === estimateHeights &&
    cached.estimateGaps === estimateGaps &&
    cached.shift === shift &&
    cached.viewTop === viewTop
  ) {
    return cached.result;
  }
  const count = rows.length;
  const live = geometryFromMeasurements(count, measurements, estimateHeights, estimateGaps, shift);
  if (count === 0) return live;
  const viewIdx = Math.max(0, Math.min(count - 1, live.upperBoundTop(viewTop) - 1));
  const promptIdx = newestPromptIndex(rows);
  const rawWindows: [number, number][] = [
    [Math.max(0, viewIdx - SNAPSHOT_VIEW_BEFORE), Math.min(count, viewIdx + SNAPSHOT_VIEW_AFTER)],
    [Math.max(0, count - SNAPSHOT_TAIL_ROWS), count],
  ];
  if (promptIdx >= 0) {
    rawWindows.push([
      Math.max(0, promptIdx - SNAPSHOT_PROMPT_BEFORE),
      Math.min(count, promptIdx + SNAPSHOT_PROMPT_AFTER),
    ]);
  }
  const ranges = mergeSnapshotWindows(rawWindows);
  const slices: GeometrySlice[] = ranges.map(([start, end]) => {
    const len = end - start;
    const tops = new Float64Array(len);
    const heights = new Float64Array(len);
    const gaps = new Float64Array(len);
    for (let i = 0; i < len; i += 1) {
      const idx = start + i;
      tops[i] = live.topAt(idx);
      heights[i] = live.heightAt(idx);
      gaps[i] = live.gapAt(idx);
    }
    return { start, end, tops, heights, gaps };
  });
  const totalHeight = live.totalHeight;
  const firstSlice = slices[0]!;
  const lastSlice = slices[slices.length - 1]!;
  const lastLen = lastSlice.end - lastSlice.start;
  const endTop = lastSlice.tops[lastLen - 1]! + lastSlice.heights[lastLen - 1]!;
  const firstTop = firstSlice.tops[0]!;
  const topAt = (index: number): number => {
    if (index < 0) return 0;
    if (index >= count) return endTop;
    for (let s = 0; s < slices.length; s += 1) {
      const slice = slices[s]!;
      if (index < slice.start) {
        if (s === 0) return firstTop - (slice.start - index);
        const prev = slices[s - 1]!;
        const prevLast = prev.end - prev.start - 1;
        const prevEnd = prev.tops[prevLast]! + prev.heights[prevLast]!;
        const span = Math.max(1, slice.start - prev.end + 1);
        return prevEnd + ((slice.tops[0]! - prevEnd) * (index - prev.end + 1)) / span;
      }
      if (index < slice.end) return slice.tops[index - slice.start]!;
    }
    return endTop;
  };
  const heightAt = (index: number): number => {
    if (index < 0 || index >= count) return 0;
    for (let s = 0; s < slices.length; s += 1) {
      const slice = slices[s]!;
      if (index < slice.start) return 0;
      if (index < slice.end) return slice.heights[index - slice.start]!;
    }
    return 0;
  };
  const gapAt = (index: number): number => {
    if (index < 0 || index >= count) return 0;
    for (let s = 0; s < slices.length; s += 1) {
      const slice = slices[s]!;
      if (index < slice.start) return 0;
      if (index < slice.end) return slice.gaps[index - slice.start]!;
    }
    return 0;
  };
  const upperBoundTop = (target: number): number => {
    let targetSlice = slices[0]!;
    if (target < targetSlice.tops[0]!) return targetSlice.start;
    for (let s = 1; s < slices.length; s += 1) {
      const slice = slices[s]!;
      if (slice.tops[0]! <= target) targetSlice = slice;
      else break;
    }
    let lo = targetSlice.start;
    let hi = targetSlice.end;
    const { start, tops } = targetSlice;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (tops[mid - start]! <= target) lo = mid + 1;
      else hi = mid;
    }
    return lo;
  };
  const result: LayoutGeometry = {
    count,
    totalHeight,
    topAt,
    heightAt,
    gapAt,
    upperBoundTop,
    scan: () => {},
  };
  const wasEmpty = sameTurnSnapshotCache === undefined;
  sameTurnSnapshotCache = { rows, measurements, estimateHeights, estimateGaps, shift, viewTop, result };
  if (wasEmpty) {
    queueMicrotask(() => {
      sameTurnSnapshotCache = undefined;
    });
  }
  return result;
}

export type TailPlanInput = {
  session: string;
  tookSession: boolean;
  rows: readonly AcpmuxRow[];
  measurements: readonly VirtualItem[];
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
  shift: number;
  follows: boolean;
  running: boolean;
  /// Monotonic tick from component state so React Compiler invalidates memoized `plan()` results
  /// when `drop()` or quiet timers fire.
  tick?: number;
};

/// Pure-plan / effect-commit wrapper around `tailRoomFor` for `TanStackTranscript`.
/// Uses geometry-local row end (`topAt(last) + heightAt(last)`) so changes to `paddingStart`,
/// `paddingEnd`, `origin`, or `holdOffset` never masquerade as row growth or shrinkage.
export class TailRoomTracker {
  private session: string | undefined;
  private tail: TailRoom | undefined;
  private prev: (TailRows & { viewTop: number }) | undefined;
  private prevMeasured = true;

  plan(input: TailPlanInput): TailRoom | undefined {
    const sameSession = this.session === input.session || (input.tookSession && this.session === "");
    const base = sameSession ? this.tail : undefined;
    const before = sameSession ? this.prev : undefined;
    const geometry = geometryFromMeasurements(
      input.rows.length,
      input.measurements,
      input.estimateHeights,
      input.estimateGaps,
      input.shift,
    );
    return tailRoomFor(base, before, {
      rows: input.rows,
      geometry,
      end: geometry.totalHeight,
      follows: input.follows,
      // Only hold newly freed tail room when the committed in-view tail was DOM-measured;
      // first-time estimate -> measurement settling on chat switch or tab reveal is not a
      // mid-turn row collapse and must never create phantom bottom padding that later drops.
      running: input.running && (!sameSession || this.prevMeasured),
    });
  }

  commit(
    session: string,
    tail: TailRoom | undefined,
    rows: readonly AcpmuxRow[],
    measurements: readonly VirtualItem[],
    estimateHeights: Float64Array,
    estimateGaps: Float64Array,
    shift: number,
    viewTop: number,
    hasCachedSize?: (index: number) => boolean,
  ): void {
    this.session = session;
    this.tail = tail;
    const geometry = snapshotGeometryFromMeasurements(
      rows,
      measurements,
      estimateHeights,
      estimateGaps,
      shift,
      viewTop,
    );
    let measured = true;
    if (hasCachedSize && rows.length > 0) {
      const promptIdx = newestPromptIndex(rows);
      if (promptIdx >= 0) {
        let viewIdx = Math.max(0, Math.min(rows.length - 1, geometry.upperBoundTop(viewTop) - 1));
        while (viewIdx < rows.length - 1 && geometry.topAt(viewIdx) + geometry.heightAt(viewIdx) <= viewTop) {
          viewIdx += 1;
        }
        const tailFrom = Math.max(promptIdx, viewIdx);
        for (let i = tailFrom; i < rows.length; i += 1) {
          if (!hasCachedSize(i)) {
            measured = false;
            break;
          }
        }
      }
    }
    this.prevMeasured = measured;
    this.prev = {
      rows,
      geometry,
      end: geometry.totalHeight,
      viewTop,
    };
  }

  drop(): boolean {
    if (!this.tail || this.tail.hold <= 0) return false;
    this.tail = { prompt: this.tail.prompt, hold: 0 };
    return true;
  }

  reset(session: string): void {
    this.session = session;
    this.tail = undefined;
    this.prev = undefined;
    this.prevMeasured = false;
  }
}

/// Target px of the previous turn kept peeking above a sent prompt when `sendScrollsToTop` is on.
export const SCROLL_PREVIOUS_ITEM_PEEK = 56;

/// Queued steers / follow-up prompts sit below the running turn until that turn finishes, so they
/// must not steal the active turn's `sendTopRoom` anchor from the running prompt above them.
export function isQueuedSteerRow(row: AcpmuxRow): boolean {
  return row.steer === "waiting" || row.delivery?.queued === true;
}

/// Finds the active turn's prompt row (preferring the latest non-queued user bubble over a waiting
/// steer below running work, falling back to a waiting steer only if no earlier user bubble exists).
export function findActiveTurnPromptIndex(rows: readonly AcpmuxRow[]): number {
  let fallback = -1;
  for (let i = rows.length - 1; i >= 0; i -= 1) {
    const row = rows[i]!;
    if (row.kind === "user" && !isLineRow(row)) {
      if (!isQueuedSteerRow(row)) return i;
      if (fallback === -1) fallback = i;
    }
  }
  return fallback;
}

export type SendTopState = {
  session: string | undefined;
  promptId: string | undefined;
  canonicalPromptId?: string;
  room: number;
  released?: boolean;
};

export type SendTopPlan = {
  session: string | undefined;
  promptId: string | undefined;
  canonicalPromptId?: string;
  room: number;
  anchored: boolean;
  anchorToRemember?: string;
};

/// Whether a prompt row matches the previously tracked `SendTopState` prompt, including across
/// optimistic `local-<promptId>` -> canonical `user-<seq>` settlement.
export function isSameSendTopPrompt(
  prevState: Pick<SendTopState, "promptId" | "canonicalPromptId">,
  promptId: string | undefined,
  promptCanonicalId: string | undefined,
): boolean {
  if (!promptId) return false;
  if (prevState.promptId === promptId) return true;
  return (
    promptCanonicalId !== undefined &&
    prevState.canonicalPromptId !== undefined &&
    prevState.canonicalPromptId === promptCanonicalId
  );
}

/// Pure synchronous last-turn viewport floor computed directly from `measurementsCache` during render
/// so collapsing or expanding a tool call inside an anchored turn adjusts `paddingEnd` in the exact
/// same DOM commit (zero intermediate spacer shrink, zero browser scrollTop clamp, zero 1-frame jump).
/// Only with Settings `agentPane.display.sendScrollsToTop` on (`sendTop`, off by default): off, a send
/// keeps earlier chat in view (issue 51841) and no blank room is held under the newest prompt, so it never
/// sits at the top of the pane while the agent works.
export function computeSendTopPlan(input: {
  sendTop: boolean;
  sessionId: string | undefined;
  rows: readonly AcpmuxRow[];
  sentPromptIds: ReadonlySet<string>;
  rememberedAnchor?: string;
  measurements: readonly Pick<VirtualItem, "start" | "end">[];
  canLoadNewer: boolean;
  boxHeight: number;
  topInset: number;
  contentStart: number;
  origin: number;
  baseBottomPadding: number;
  prevState: SendTopState;
}): SendTopPlan {
  const {
    sendTop,
    sessionId,
    rows,
    sentPromptIds,
    rememberedAnchor,
    measurements,
    canLoadNewer,
    boxHeight,
    topInset,
    contentStart,
    origin,
    baseBottomPadding,
    prevState,
  } = input;
  if (!sendTop || canLoadNewer || boxHeight <= 0 || rows.length === 0) {
    return { session: sessionId, promptId: undefined, room: 0, anchored: false };
  }
  const promptIdx = findActiveTurnPromptIndex(rows);
  const promptRow = promptIdx > 0 ? rows[promptIdx] : undefined;
  const promptId = promptRow?.id;
  if (!promptId || !promptRow) {
    return { session: sessionId, promptId: undefined, room: 0, anchored: false };
  }
  const promptCanonicalId = canonicalPromptId(promptRow);
  const sentHere = sentPromptIds.has(promptId);
  const anchored = sentHere || (rememberedAnchor !== undefined && rememberedAnchor === promptId);
  if (!anchored) {
    return { session: sessionId, promptId: undefined, room: 0, anchored: false };
  }
  // Once the reader scrolls up out of an anchored send (`released`), freeze `sendTopRoom` for this
  // prompt (including across optimistic `local-<promptId>` -> canonical `user-<seq>` settlement) so
  // streaming growth or tool-call expansion does not shrink `paddingEnd` and clamp `scrollTop`.
  const prevSession = prevState.session ?? "";
  const curSession = sessionId ?? "";
  if (prevState.released && prevSession === curSession && isSameSendTopPrompt(prevState, promptId, promptCanonicalId)) {
    return {
      session: sessionId,
      promptId,
      ...(promptCanonicalId !== undefined ? { canonicalPromptId: promptCanonicalId } : {}),
      room: prevState.room,
      anchored: true,
      anchorToRemember: sentHere ? promptId : undefined,
    };
  }
  const promptItem = measurements[promptIdx];
  const lastItem = measurements[rows.length - 1];
  if (!promptItem || !lastItem) {
    return {
      session: sessionId,
      promptId: prevSession === curSession ? prevState.promptId : undefined,
      ...(prevSession === curSession && prevState.canonicalPromptId !== undefined
        ? { canonicalPromptId: prevState.canonicalPromptId }
        : {}),
      room: prevSession === curSession ? prevState.room : 0,
      anchored: true,
      anchorToRemember: sentHere ? promptId : undefined,
    };
  }
  // Subtract `origin = Math.max(olderRoomPx, footRoom)` so short foot-seated chats or chats with an
  // older-history reserve spacer do not mistake `origin` padding for preceding content above the prompt.
  if (promptItem.start - origin <= contentStart + SCROLL_PREVIOUS_ITEM_PEEK * 2) {
    return {
      session: sessionId,
      promptId: undefined,
      room: 0,
      anchored: true,
      anchorToRemember: sentHere ? promptId : undefined,
    };
  }
  const visibleHeight = Math.max(0, boxHeight - topInset - baseBottomPadding);
  const targetEnd = Math.ceil(promptItem.start + visibleHeight - SCROLL_PREVIOUS_ITEM_PEEK);
  const rawTail = Math.max(0, targetEnd - lastItem.end);
  const needed = rawTail <= 2 ? 0 : rawTail;
  return {
    session: sessionId,
    promptId,
    ...(promptCanonicalId !== undefined ? { canonicalPromptId: promptCanonicalId } : {}),
    room: needed,
    anchored: true,
    anchorToRemember: sentHere ? promptId : undefined,
  };
}

/// Computes `footRoom` with strict mutual exclusion against `sendTopRoom` so short foot-seated chats
/// never double-count top `footRoom` and bottom `sendTopRoom` simultaneously.
export function computeFootRoom(input: {
  shouldSeatAtFoot: boolean;
  sendTopRoom: number;
  boxHeight: number;
  rowCount: number;
  rawContentHeight: number;
  footHoldRoom?: number;
}): number {
  const { shouldSeatAtFoot, sendTopRoom, boxHeight, rowCount, rawContentHeight, footHoldRoom } = input;
  if (!shouldSeatAtFoot || sendTopRoom > 0 || boxHeight <= 0 || rowCount === 0) return 0;
  if (footHoldRoom !== undefined) return footHoldRoom;
  return Math.max(0, boxHeight - rawContentHeight);
}

/// Computes the compensating `liveTailRoom` from `liveTailFloor` (DOM scroll coordinates) against
/// `lastItemEnd` (virtualizer coordinates, shifted visually by `-holdOffset`).
export function computeLiveTailRoom(input: {
  liveTailFloor: number;
  lastItemEnd: number;
  holdOffset: number;
  baseBottomPadding: number;
  sendTopRoom: number;
}): number {
  const { liveTailFloor, lastItemEnd, holdOffset, baseBottomPadding, sendTopRoom } = input;
  if (liveTailFloor <= 0 || sendTopRoom !== 0) return 0;
  const naturalEnd = lastItemEnd - holdOffset + baseBottomPadding;
  return Math.max(0, Math.ceil(liveTailFloor - naturalEnd));
}

/// Reconciles a tracked `lastScrollTop` against real DOM scroll geometry when `paddingEnd` shrinks
/// while `!following`. Only returns `domScrollTop` when the browser actually clamped `domScrollTop`
/// below `lastScrollTop` against the real `maxTop` (including `domScrollHeight`), so a temporarily
/// underestimated `totalSize` never overwrites `lastScrollTop` or desyncs the virtualizer.
export function reconcileClampedScrollTop(input: {
  lastScrollTop: number;
  domScrollTop: number;
  domScrollHeight: number;
  totalSize: number;
  placedTotalHeight: number;
  viewHeight: number;
}): number | undefined {
  const { lastScrollTop, domScrollTop, domScrollHeight, totalSize, placedTotalHeight, viewHeight } = input;
  if (viewHeight <= 0) return undefined;
  const domMaxTop = Math.max(0, domScrollHeight - viewHeight);
  const realMaxTop = Math.max(0, Math.max(domScrollHeight, totalSize, placedTotalHeight) - viewHeight);
  if (lastScrollTop > realMaxTop + 0.5 && domScrollTop < lastScrollTop - 0.5 && domScrollTop <= domMaxTop + 1) {
    return domScrollTop;
  }
  return undefined;
}

/// Whether `sessionKey` adoption from an empty/sessionless new chat (`shownSession.key === ""`)
/// should preserve continuity (`tookSession = true`) without hiding the transcript behind
/// `data-pending-scroll` or wiping `sentPromptIds`. Handles both the two-render path (`hadRows === true`)
/// and the single-render path where the first prompt and `sessionId` land together (`hadRows === false`).
export function didTakeSession(input: {
  switched: boolean;
  shownSessionKey: string;
  shownHadRows: boolean;
  shownSends: number;
  sessionKey: string;
  positionedIsSessionless: boolean;
  openAt: boolean;
  canLoadOlder: boolean;
  canLoadNewer: boolean;
  sends: number;
  rows: readonly AcpmuxRow[];
}): boolean {
  const {
    switched,
    shownSessionKey,
    shownHadRows,
    shownSends,
    sessionKey,
    positionedIsSessionless,
    openAt,
    canLoadOlder,
    canLoadNewer,
    sends,
    rows,
  } = input;
  if (!switched || shownSessionKey !== "" || sessionKey === "" || openAt) return false;
  if (positionedIsSessionless || shownHadRows) return true;
  if (canLoadOlder || canLoadNewer || rows.length === 0) return false;
  if (sends > shownSends) return true;
  let hasPendingPrompt = false;
  for (const row of rows) {
    if (row.pending === true) {
      if (row.kind === "user" && !isLineRow(row)) hasPendingPrompt = true;
      continue;
    }
    if (
      row.id === LIVE_THINKING ||
      row.kind === DATE ||
      row.kind === THINKING ||
      row.kind === WORKING ||
      (row.kind === WORKED && row.turnPhase === "running")
    ) {
      continue;
    }
    return false;
  }
  return hasPendingPrompt;
}

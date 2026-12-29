// Which of the compact rail's rows are in the DOM. A long chat has a row per prompt (1,000 for a
// 2,000-row chat), and every layout the transcript forces (it measures its rows on each commit)
// laid out all of them: the rail cost 34 ms per frame at p95 while scrolling such a chat and 42 ms
// while a reply streamed (bench/thread-minimap-frame-cost.bench.ts). The rail draws only the rows
// in its own view, with some past each edge, and the rows focus or a card needs; spacers keep the
// list as tall as all of its rows, so its scroll, the fades and every row's place stay the same.
import { ROW_PITCH } from "./model";

/// The fewest rows past each edge of the rail's view that stay drawn, so a scroll or a glide of a
/// few rows shows rows already laid out.
export const TICK_OVERSCAN = 12;

/// Rows past each edge of a view `rows` tall: a quarter of the view, at least TICK_OVERSCAN. A fast
/// wheel or fling moves the list hundreds of px a frame, and Chromium can scroll it on its compositor
/// a frame before the list's scroll event moves the window; the rows past the window are the gap,
/// which paints resting ticks (threadMinimap.css) so even such a frame shows no blank strip.
export function tickOverscan(rows: number): number {
  return Math.max(TICK_OVERSCAN, Math.ceil(rows / 4));
}

function pushMergedRange(merged: Array<[number, number]>, start: number, stop: number): void {
  const len = merged.length;
  if (len > 0 && start <= merged[len - 1]![1]) {
    if (stop > merged[len - 1]![1]) merged[len - 1]![1] = stop;
  } else if (stop > start) {
    merged.push([start, stop]);
  }
}

function mergeExtraKeep(
  first: number,
  end: number,
  count: number,
  last: number,
  keep: ReadonlyArray<number | undefined>,
  startIndex: number,
  firstExtra: number,
): Array<[number, number]> {
  let e0 = firstExtra;
  let e1 = -1;
  let e2 = -1;
  let extraCount = 1;
  let extra: number[] | undefined;
  for (let i = startIndex + 1; i < keep.length; i += 1) {
    const index = keep[i];
    if (index !== undefined && index >= 0 && index < count && (index < first || index >= last)) {
      if (extraCount === 1) {
        e1 = index;
        extraCount = 2;
      } else if (extraCount === 2) {
        e2 = index;
        extraCount = 3;
      } else {
        if (extra === undefined) extra = [e0, e1, e2, index];
        else extra.push(index);
        extraCount += 1;
      }
    }
  }
  if (extraCount === 1) {
    if (end <= first) return [[e0, e0 + 1]];
    if (e0 < first) {
      return e0 + 1 >= first
        ? [[e0, Math.max(end, e0 + 1)]]
        : [
            [e0, e0 + 1],
            [first, end],
          ];
    }
    return e0 <= end
      ? [[first, Math.max(end, e0 + 1)]]
      : [
          [first, end],
          [e0, e0 + 1],
        ];
  }
  if (extraCount === 2) {
    if (e0 > e1) {
      const t = e0;
      e0 = e1;
      e1 = t;
    }
    const merged: Array<[number, number]> = [];
    let baseInserted = end <= first;
    if (!baseInserted && first <= e0) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, e0, e0 + 1);
    if (!baseInserted && first <= e1) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, e1, e1 + 1);
    if (!baseInserted) pushMergedRange(merged, first, end);
    return merged;
  }
  if (extraCount === 3) {
    if (e0 > e1) {
      const t = e0;
      e0 = e1;
      e1 = t;
    }
    if (e1 > e2) {
      const t = e1;
      e1 = e2;
      e2 = t;
    }
    if (e0 > e1) {
      const t = e0;
      e0 = e1;
      e1 = t;
    }
    const merged: Array<[number, number]> = [];
    let baseInserted = end <= first;
    if (!baseInserted && first <= e0) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, e0, e0 + 1);
    if (!baseInserted && first <= e1) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, e1, e1 + 1);
    if (!baseInserted && first <= e2) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, e2, e2 + 1);
    if (!baseInserted) pushMergedRange(merged, first, end);
    return merged;
  }
  if (extra!.length <= 16) {
    for (let i = 1; i < extra!.length; i += 1) {
      const value = extra![i]!;
      let j = i - 1;
      while (j >= 0 && extra![j]! > value) {
        extra![j + 1] = extra![j]!;
        j -= 1;
      }
      extra![j + 1] = value;
    }
  } else {
    extra!.sort((a, b) => a - b);
  }
  const merged: Array<[number, number]> = [];
  let baseInserted = end <= first;
  for (let i = 0; i < extra!.length; i += 1) {
    const idx = extra![i]!;
    if (!baseInserted && first <= idx) {
      pushMergedRange(merged, first, end);
      baseInserted = true;
    }
    pushMergedRange(merged, idx, idx + 1);
  }
  if (!baseInserted) pushMergedRange(merged, first, end);
  return merged;
}

/// Half-open ranges of row indexes to draw, sorted and disjoint: the rows the list's view shows
/// (`listTop`, `height` in px) with tickOverscan past each edge, plus each of `keep` (the focused,
/// hovered and described rows, which must stay mounted for focus and aria). The window's ends snap
/// to steps of half the overscan, so it moves (and the list renders its rows) once per step of a
/// scroll, not once per row, and each edge always has at least the overscan drawn past it.
export function tickRanges(
  count: number,
  listTop: number,
  height: number,
  keep: ReadonlyArray<number | undefined> = [],
  pitch = ROW_PITCH,
): Array<[number, number]> {
  if (count <= 0) return [];
  // An offset past the list's end (it had more rows: another chat, before its scroll catches up)
  // reads as the end, so the rows draw.
  const view = Math.max(0, height);
  const top = Math.max(0, Math.min(listTop, count * pitch - view));
  const overscan = tickOverscan(Math.ceil(view / pitch));
  const step = Math.max(1, Math.ceil(overscan / 2));
  const first = Math.max(0, Math.floor((Math.floor(top / pitch) - overscan) / step) * step);
  const last = Math.min(count, Math.ceil((Math.ceil((top + view) / pitch) + overscan) / step) * step);
  const end = Math.max(first, last);
  for (let i = 0; i < keep.length; i += 1) {
    const index = keep[i];
    if (index !== undefined && index >= 0 && index < count && (index < first || index >= last)) {
      return mergeExtraKeep(first, end, count, last, keep, i, index);
    }
  }
  return end > first ? [[first, end]] : [];
}

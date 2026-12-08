// Lightweight adapter exposing the structural subset of ListEngine consumed by the shared
// transcript hooks (`useListKeys`, `useListFind`, `useListReveal`, `useListJumpUp`,
// `useListArrivals`) on top of `TanStackTranscript`.

import { cssEscape } from "../../../cssEscape";
import type { AcpmuxRow, PlacedLayout } from "../model";
import { indexOfRow } from "../transcript/rowIndex";
import { restingAnchor } from "../transcript/scrollAnchors";
import type { ListGlide, ListPlace } from "./listEngine";

export type VirtualAdapterSnapshot = {
  scroller: HTMLDivElement | null;
  thread: HTMLDivElement | null;
  rows: readonly AcpmuxRow[];
  layout: PlacedLayout;
  viewHeight: number;
  topInset: number;
  dockSpace: number;
  footRoom: number;
  following: boolean;
  released: boolean;
  onScrollToRow: (rowId: string, topOffset?: number, within?: number, glide?: ListGlide) => boolean;
  onStay: () => void;
};

export class VirtualListAdapter {
  private snap: VirtualAdapterSnapshot | undefined;
  private watchers = new Set<(byHand: boolean) => void>();
  private readers = new Set<() => void>();
  private inputEpoch = 0;
  private jumpCount = 0;
  private lastMoveAt = Number.NEGATIVE_INFINITY;
  private rowHint = { current: -1 };

  get jumps(): number {
    return this.jumpCount;
  }

  get following(): boolean {
    return this.snap?.following ?? true;
  }

  sync(next: VirtualAdapterSnapshot): void {
    this.snap = next;
  }

  noteInput(): void {
    this.inputEpoch += 1;
    for (const reader of this.readers) reader();
  }

  noteMove(byHand: boolean): void {
    if (byHand) {
      this.inputEpoch += 1;
      this.lastMoveAt = performance.now();
    }
    for (const watcher of this.watchers) watcher(byHand);
    if (byHand) for (const reader of this.readers) reader();
  }

  /// Calls `listener` at each input and hand scroll of the reader's, never for the list's own writes
  /// (listEngine.ts `watchReader`): the chat's frame budget reads frames after them (useListFrameBudget.ts).
  watchReader(listener: () => void): () => void {
    this.readers.add(listener);
    return () => {
      this.readers.delete(listener);
    };
  }

  untilInput(): () => boolean {
    const epoch = this.inputEpoch;
    return () => this.inputEpoch === epoch;
  }

  watch(callback: (byHand: boolean) => void): () => void {
    this.watchers.add(callback);
    return () => {
      this.watchers.delete(callback);
    };
  }

  movedWithin(ms: number): boolean {
    return performance.now() - this.lastMoveAt <= ms;
  }

  nearFirstRow(viewports: number): boolean {
    const s = this.snap;
    if (!s || !s.scroller || s.viewHeight <= 0) return false;
    return s.scroller.scrollTop - s.footRoom < viewports * s.viewHeight;
  }

  node(id: string): HTMLElement | undefined {
    const host = this.snap?.thread;
    if (!host) return undefined;
    return host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(id)}"]`) ?? undefined;
  }

  stay(): void {
    this.jumpCount += 1;
    this.snap?.onStay();
  }

  scrollToRow(id: string, topOffset?: number, within?: number, glide?: ListGlide): boolean {
    this.jumpCount += 1;
    return this.snap?.onScrollToRow(id, topOffset, within, glide) ?? false;
  }

  place(): ListPlace | null | undefined {
    const s = this.snap;
    if (!s || !s.scroller) return undefined;
    return restingAnchor(s.scroller.scrollTop, s.following, s.layout, s.rows);
  }

  placeUnder(under: number): ListPlace | undefined {
    const s = this.snap;
    if (!s || !s.scroller || s.rows.length === 0) return undefined;
    const { geometry } = s.layout;
    const last = Math.min(s.rows.length, geometry.count) - 1;
    if (last < 0) return undefined;
    const top = s.scroller.scrollTop + under;
    const at = Math.max(0, Math.min(last, geometry.upperBoundTop(top) - 1));
    const row = s.rows[at];
    return row ? { rowId: row.id, offset: top - geometry.topAt(at) } : undefined;
  }

  shows(id: string): boolean {
    const s = this.snap;
    if (!s || !s.scroller || s.viewHeight <= 0) return false;
    const index = indexOfRow(s.rows, id, this.rowHint);
    if (index < 0 || index >= s.layout.geometry.count) return false;
    const top = s.layout.geometry.topAt(index);
    const bottom = top + s.layout.geometry.heightAt(index);
    const offset = s.scroller.scrollTop;
    return top >= offset + s.topInset && bottom <= offset + s.viewHeight - s.dockSpace;
  }

  showsPoint(id: string, within = 0, hint = 0): boolean | undefined {
    const s = this.snap;
    if (!s || !s.scroller || s.viewHeight <= 0) return undefined;
    const ref = { current: hint };
    const index = indexOfRow(s.rows, id, ref);
    if (index < 0 || index >= s.layout.geometry.count) return undefined;
    const at = s.layout.geometry.topAt(index) + within;
    const offset = s.scroller.scrollTop;
    return at >= offset + s.topInset && at <= offset + s.viewHeight - s.dockSpace;
  }

  showPart(
    part: Pick<Element, "getBoundingClientRect"> & { parentNode?: unknown; startContainer?: unknown },
    down: number,
  ): number | undefined {
    const s = this.snap;
    if (!s || !s.scroller || !s.thread || s.released || s.viewHeight <= 0) return undefined;
    const origin = (part.startContainer ?? part) as Node | null;
    const el = origin instanceof Element ? origin : (origin?.parentElement ?? null);
    const rowEl = el?.closest<HTMLElement>(".acpmux-row[data-row-id]");
    const rowId = rowEl?.dataset.rowId;
    if (!rowEl || !rowId || !s.thread.contains(rowEl)) return undefined;
    const box = part.getBoundingClientRect();
    const within = box.top - rowEl.getBoundingClientRect().top;
    const view = s.scroller.getBoundingClientRect();
    if (box.height > 0 && (box.top < view.top + s.topInset || box.bottom > view.bottom - s.dockSpace)) {
      this.scrollToRow(rowId, down, within);
    }
    const index = indexOfRow(s.rows, rowId, this.rowHint);
    return index < 0 || index >= s.layout.geometry.count ? undefined : s.layout.geometry.topAt(index) + within;
  }
}

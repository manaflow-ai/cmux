// Keyed external store for the active streaming tail of a chat.
//
// Design invariant:
// - Settled historical pages live immutably in TanStack Query (never cloned per streamed token).
// - Only rows currently streaming live here. Updating a row's text at 60 tok/s notifies ONLY
//   that single mounted row's subscriber (coalesced per animation frame inside startTransition),
//   so neither the list container nor sibling rows re-render during streaming.
// - On turn_end, settled rows commit atomically into the newest TanStack Query page while
//   keeping identical durable rowId keys, so React keeps the DOM node mounted and TanStack
//   Virtual keeps its measured height with zero flash or scroll jump.
import { startTransition, useSyncExternalStore } from "react";
import type { AcpmuxRow } from "../model";

const EMPTY_ORDER: readonly string[] = Object.freeze([]);

export class LiveTailStore {
  private order: readonly string[] = EMPTY_ORDER;
  private readonly rows = new Map<string, AcpmuxRow>();
  private readonly orderListeners = new Set<() => void>();
  private readonly rowListeners = new Map<string, Set<() => void>>();
  private readonly dirtyRowIds = new Set<string>();
  private flushHandle: number | undefined;

  readonly subscribeOrder = (listener: () => void): (() => void) => {
    this.orderListeners.add(listener);
    return () => {
      this.orderListeners.delete(listener);
    };
  };

  readonly getOrder = (): readonly string[] => this.order;

  readonly getServerOrder = (): readonly string[] => EMPTY_ORDER;

  subscribeRow(rowId: string, listener: () => void): () => void {
    let set = this.rowListeners.get(rowId);
    if (!set) {
      set = new Set();
      this.rowListeners.set(rowId, set);
    }
    set.add(listener);
    return () => {
      set.delete(listener);
      if (set.size === 0) this.rowListeners.delete(rowId);
    };
  }

  getRow(rowId: string): AcpmuxRow | undefined {
    return this.rows.get(rowId);
  }

  /** Inserts or replaces a live row. New IDs notify both order and row listeners; existing IDs notify only that row. */
  upsertRow(row: AcpmuxRow, immediate = false): void {
    const existed = this.rows.has(row.id);
    this.rows.set(row.id, row);
    if (!existed) {
      this.order = Object.freeze([...this.order, row.id]);
      this.emitOrder();
    }
    if (immediate) {
      this.emitRow(row.id);
    } else {
      this.scheduleRowEmit(row.id);
    }
  }

  /** Appends a streamed text delta to an active row with O(1) per-row notification. */
  appendDelta(rowId: string, delta: string): void {
    const current = this.rows.get(rowId);
    if (!current) return;
    this.rows.set(rowId, {
      ...current,
      text: `${current.text ?? ""}${delta}`,
      version: current.version + 1,
    });
    this.scheduleRowEmit(rowId);
  }

  /** Removes rows that have atomically moved into the settled TanStack Query history cache. */
  commitSettled(settledIds: readonly string[]): void {
    if (settledIds.length === 0 || this.order.length === 0) return;
    const settled = new Set(settledIds);
    const removed: string[] = [];
    for (const id of settled) {
      if (this.rows.delete(id)) removed.push(id);
      this.dirtyRowIds.delete(id);
    }
    if (removed.length === 0) return;
    const remaining = this.order.filter((id) => !settled.has(id));
    this.order = remaining.length === 0 ? EMPTY_ORDER : Object.freeze(remaining);
    this.emitOrder();
    for (const id of removed) this.emitRow(id);
  }

  clear(): void {
    if (this.flushHandle !== undefined && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(this.flushHandle);
      this.flushHandle = undefined;
    }
    this.dirtyRowIds.clear();
    if (this.rows.size === 0 && this.order.length === 0) return;
    const cleared = [...this.rows.keys()];
    this.rows.clear();
    this.order = EMPTY_ORDER;
    this.emitOrder();
    for (const id of cleared) this.emitRow(id);
  }

  private emitOrder(): void {
    for (const listener of this.orderListeners) listener();
  }

  private emitRow(rowId: string): void {
    const set = this.rowListeners.get(rowId);
    if (!set) return;
    for (const listener of set) listener();
  }

  private scheduleRowEmit(rowId: string): void {
    this.dirtyRowIds.add(rowId);
    if (this.flushHandle !== undefined) return;
    if (typeof requestAnimationFrame !== "function") {
      this.flushDirtyRows();
      return;
    }
    this.flushHandle = requestAnimationFrame(() => {
      this.flushHandle = undefined;
      this.flushDirtyRows();
    });
  }

  private flushDirtyRows(): void {
    if (this.dirtyRowIds.size === 0) return;
    const ids = [...this.dirtyRowIds];
    this.dirtyRowIds.clear();
    startTransition(() => {
      for (const id of ids) this.emitRow(id);
    });
  }
}

export function useLiveTailOrder(store: LiveTailStore): readonly string[] {
  return useSyncExternalStore(store.subscribeOrder, store.getOrder, store.getServerOrder);
}

export function useLiveTailRow(store: LiveTailStore, rowId: string, fallback: AcpmuxRow): AcpmuxRow {
  return useSyncExternalStore(
    (listener) => store.subscribeRow(rowId, listener),
    () => store.getRow(rowId) ?? fallback,
    () => fallback,
  );
}

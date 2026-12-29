import type { AcpmuxRow } from "../agent-session/acpmux/model";

/** Topology changes notify the virtualizer; token changes notify only their mounted reply.
 * The committed prefix is copied only when committed rows or live run membership changes. */
type RowListenerGroup = {
  set: Set<() => void>;
  snapshot: (() => void)[] | null;
};

const EMPTY_ROWS: readonly AcpmuxRow[] = [];

export class ChiefTranscript {
  private committed: readonly AcpmuxRow[] = EMPTY_ROWS;
  private live: readonly AcpmuxRow[] = EMPTY_ROWS;
  private value: { rows: readonly AcpmuxRow[]; working: boolean } = { rows: EMPTY_ROWS, working: false };
  private readonly listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private readonly rowListeners = new Map<string, RowListenerGroup>();
  private current = new Map<string, AcpmuxRow>();

  snapshot = () => this.value;
  row = (id: string) => this.current.get(id);
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      this.listeners.delete(listener);
      this.listenersSnapshot = null;
    };
  };
  subscribeRow = (id: string, listener: () => void) => {
    let group = this.rowListeners.get(id);
    if (!group) {
      group = { set: new Set(), snapshot: null };
      this.rowListeners.set(id, group);
    }
    group.set.add(listener);
    group.snapshot = null;
    return () => {
      group.set.delete(listener);
      group.snapshot = null;
      if (group.set.size === 0) this.rowListeners.delete(id);
    };
  };

  private notifyRow(id: string): void {
    const group = this.rowListeners.get(id);
    if (!group || group.set.size === 0) return;
    if (group.snapshot === null) {
      group.snapshot = Array.from(group.set);
    }
    const snapshot = group.snapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }

  update = (committed: readonly AcpmuxRow[], live: readonly AcpmuxRow[]) => {
    let structural = committed !== this.committed || live.length !== this.live.length;
    let working = false;
    const previous = this.current;
    const nextCurrent = new Map<string, AcpmuxRow>();
    for (let i = 0; i < live.length; i += 1) {
      const row = live[i]!;
      nextCurrent.set(row.id, row);
      if (row.streaming) working = true;
      if (!structural) {
        const prevRow = this.live[i];
        if (!prevRow || row.id !== prevRow.id || row.streaming !== prevRow.streaming) {
          structural = true;
        }
      }
    }
    this.current = nextCurrent;
    this.committed = committed;
    this.live = live;
    if (structural) {
      const rows = committed.length === 0 ? live : live.length === 0 ? committed : [...committed, ...live];
      this.value = { rows, working };
      if (this.listeners.size > 0) {
        if (this.listenersSnapshot === null) {
          this.listenersSnapshot = Array.from(this.listeners);
        }
        const snapshot = this.listenersSnapshot;
        for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
      }
    }
    if (this.rowListeners.size === 0) return;
    for (const [id, prevRow] of previous) {
      if (nextCurrent.get(id) !== prevRow) this.notifyRow(id);
    }
    for (const [id] of nextCurrent) {
      if (!previous.has(id)) this.notifyRow(id);
    }
  };
}

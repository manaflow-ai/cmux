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
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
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
      if (group.set.delete(listener)) group.snapshot = null;
      if (group.set.size === 0) this.rowListeners.delete(id);
    };
  };

  private notifyRow(id: string): void {
    const group = this.rowListeners.get(id);
    if (!group) return;
    const size = group.set.size;
    if (size === 0) return;
    if (size === 1) {
      for (const listener of group.set) {
        listener();
        return;
      }
    }
    if (group.snapshot === null) {
      group.snapshot = Array.from(group.set);
    }
    const snapshot = group.snapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }

  update = (committed: readonly AcpmuxRow[], live: readonly AcpmuxRow[]) => {
    const prevLive = this.live;
    const liveLen = live.length;
    let structural = committed !== this.committed || liveLen !== prevLive.length;
    if (!structural) {
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        const prev = prevLive[i]!;
        if (row.id !== prev.id || row.streaming !== prev.streaming) {
          structural = true;
          break;
        }
      }
    }
    this.committed = committed;
    this.live = live;
    if (!structural && liveLen === this.current.size) {
      const current = this.current;
      const rowListeners = this.rowListeners;
      const hasRowListeners = rowListeners.size > 0;
      let changedId: string | undefined;
      let changedIds: string[] | undefined;
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        const id = row.id;
        if (current.get(id) !== row) {
          current.set(id, row);
          if (hasRowListeners && rowListeners.has(id)) {
            if (changedId === undefined) changedId = id;
            else {
              if (!changedIds) changedIds = [changedId];
              changedIds.push(id);
            }
          }
        }
      }
      if (changedIds) {
        for (let i = 0; i < changedIds.length; i += 1) this.notifyRow(changedIds[i]!);
      } else if (changedId !== undefined) {
        this.notifyRow(changedId);
      }
      return;
    }
    const previous = this.current;
    const nextCurrent = new Map<string, AcpmuxRow>();
    if (structural) {
      const rows = committed.length === 0 ? live : liveLen === 0 ? committed : [...committed, ...live];
      let working = false;
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        nextCurrent.set(row.id, row);
        if (row.streaming) working = true;
      }
      this.current = nextCurrent;
      this.value = { rows, working };
      const size = this.listeners.size;
      if (size === 1) {
        for (const listener of this.listeners) {
          listener();
          break;
        }
      } else if (size > 1) {
        if (this.listenersSnapshot === null) {
          this.listenersSnapshot = Array.from(this.listeners);
        }
        const snapshot = this.listenersSnapshot;
        for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
      }
    } else {
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        nextCurrent.set(row.id, row);
      }
      this.current = nextCurrent;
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

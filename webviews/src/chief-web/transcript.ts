import type { AcpmuxRow } from "../agent-session/acpmux/model";

/** Topology changes notify the virtualizer; token changes notify only their mounted reply.
 * The committed prefix is copied only when committed rows or live run membership changes. */
export class ChiefTranscript {
  private committed: readonly AcpmuxRow[] = [];
  private live: readonly AcpmuxRow[] = [];
  private value: { rows: readonly AcpmuxRow[]; working: boolean } = { rows: [], working: false };
  private readonly listeners = new Set<() => void>();
  private readonly rowListeners = new Map<string, Set<() => void>>();
  private current = new Map<string, AcpmuxRow>();

  snapshot = () => this.value;
  row = (id: string) => this.current.get(id);
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
  subscribeRow = (id: string, listener: () => void) => {
    let group = this.rowListeners.get(id);
    if (!group) this.rowListeners.set(id, (group = new Set()));
    group.add(listener);
    return () => {
      group.delete(listener);
      if (!group.size) this.rowListeners.delete(id);
    };
  };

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
        for (let i = 0; i < changedIds.length; i += 1) {
          const group = rowListeners.get(changedIds[i]!);
          if (group) for (const listener of group) listener();
        }
      } else if (changedId !== undefined) {
        const group = rowListeners.get(changedId);
        if (group) for (const listener of group) listener();
      }
      return;
    }
    const previous = this.current;
    const nextCurrent = new Map<string, AcpmuxRow>();
    if (structural) {
      const rows = committed.slice();
      let working = false;
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        rows.push(row);
        nextCurrent.set(row.id, row);
        if (row.streaming) working = true;
      }
      this.current = nextCurrent;
      this.value = { rows, working };
      for (const listener of this.listeners) listener();
    } else {
      for (let i = 0; i < liveLen; i += 1) {
        const row = live[i]!;
        nextCurrent.set(row.id, row);
      }
      this.current = nextCurrent;
    }
    if (this.rowListeners.size > 0) {
      for (const [id, prevRow] of previous) {
        if (nextCurrent.get(id) !== prevRow) {
          const group = this.rowListeners.get(id);
          if (group) for (const listener of group) listener();
        }
      }
      for (const [id, nextRow] of nextCurrent) {
        if (!previous.has(id) && nextRow !== undefined) {
          const group = this.rowListeners.get(id);
          if (group) for (const listener of group) listener();
        }
      }
    }
  };
}

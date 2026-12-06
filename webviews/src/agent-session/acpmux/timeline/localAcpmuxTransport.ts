// LocalAcpmuxTransport: implements host-addressable ChatSessionTransport (SessionRef = { hostId, sessionId })
// over an in-page AcpmuxDirectClient so the chat timeline stays decoupled from any single daemon wire.
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import type { ChatSessionTransport, LiveEvent, PageCursor, RowPage, SessionRef } from "./transport";

export type LocalAcpmuxClientLike = {
  getSnapshot: () => AcpmuxSnapshot;
  subscribe: (listener: (snapshot: AcpmuxSnapshot) => void) => () => void;
  loadOlder: (beforeSeq?: number, fill?: boolean, rising?: boolean, readAhead?: boolean) => Promise<void>;
};

function sliceWindow(
  rows: readonly AcpmuxRow[],
  beforeCursor: PageCursor | undefined,
  afterCursor: PageCursor | undefined,
  limit: number,
  hasOlderOnDaemon: boolean,
  cursorSeq: number,
): RowPage {
  let start: number;
  let end: number;
  if (afterCursor !== undefined) {
    start = Math.min(rows.length, Math.max(0, Number(afterCursor)));
    end = Math.min(rows.length, start + limit);
  } else {
    end = beforeCursor === undefined ? rows.length : Math.min(rows.length, Math.max(0, Number(beforeCursor)));
    start = Math.max(0, end - limit);
  }
  const pageRows = Object.freeze(rows.slice(start, end));
  const hasBefore = start > 0 || hasOlderOnDaemon;
  const hasAfter = end < rows.length;
  return Object.freeze({
    rows: pageRows,
    hasBefore,
    hasAfter,
    beforeCursor: hasBefore ? String(start) : undefined,
    afterCursor: hasAfter ? String(end) : undefined,
    cursorSeq,
    edition: 1,
  });
}

export function createLocalAcpmuxTransport(client: LocalAcpmuxClientLike): ChatSessionTransport {
  return {
    async fetchPage(
      _ref: SessionRef,
      query: { beforeCursor?: PageCursor; afterCursor?: PageCursor; limit?: number },
    ): Promise<RowPage> {
      const limit = query.limit ?? 80;
      let snap = client.getSnapshot();
      const seq = snap.historyFrom ?? 0;
      if (query.beforeCursor === "0" && snap.canLoadOlder) {
        const beforeCount = snap.rows.length;
        await client.loadOlder(undefined, false, true, false);
        snap = client.getSnapshot();
        const added = Math.max(0, snap.rows.length - beforeCount);
        const pageRows = Object.freeze(snap.rows.slice(0, added || Math.min(limit, snap.rows.length)));
        const hasAfter = snap.rows.length > pageRows.length;
        return Object.freeze({
          rows: pageRows,
          hasBefore: snap.canLoadOlder,
          hasAfter,
          beforeCursor: snap.canLoadOlder ? "0" : undefined,
          afterCursor: hasAfter ? String(pageRows.length) : undefined,
          cursorSeq: snap.historyFrom ?? seq,
          edition: 1,
        });
      }
      return sliceWindow(snap.rows, query.beforeCursor, query.afterCursor, limit, snap.canLoadOlder, seq);
    },

    subscribeLive(
      ref: SessionRef,
      _options: { afterCursor?: number; visible: boolean },
      onEvent: (event: LiveEvent) => void,
    ): () => void {
      let lastTailId: string | undefined;
      let lastTailVersion = -1;
      let seq = 0;
      let wasWorking = false;

      return client.subscribe((snap) => {
        if (snap.sessionId && snap.sessionId !== ref.sessionId) return;
        const tail = snap.rows.at(-1);
        if (tail && (tail.streaming || snap.isWorking)) {
          if (tail.id !== lastTailId || tail.version !== lastTailVersion) {
            lastTailId = tail.id;
            lastTailVersion = tail.version;
            seq += 1;
            onEvent({ kind: "row_upsert", seq, row: tail });
          }
          wasWorking = true;
          return;
        }
        if (wasWorking && !snap.isWorking) {
          wasWorking = false;
          const settledRows = lastTailId ? snap.rows.filter((r) => r.id === lastTailId) : [];
          lastTailId = undefined;
          lastTailVersion = -1;
          seq += 1;
          onEvent({ kind: "turn_settled", seq, rows: settledRows });
        }
      });
    },
  };
}

// Live transcript row subscription bridge: pushes streaming reply chunks directly into LiveTailStore
// (O(1) single-row re-render via useLiveTailRow with zero rows.slice() array cloning) and reports
// drawn state back to the pane's fast-path stores.
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createLiveLinePulse } from "../conversation/liveLinePulse";
import { THINKING } from "../conversation/turns";
import { drewHiddenRows } from "../hiddenReply";
import { drewLiveLine, liveCallLineHeard } from "../liveCallLine";
import { drewThoughts, lineHeardNow, liveThoughtHeard } from "../liveThought";
import type { AcpmuxRow } from "../model";
import { drewStreamingRow, streamingRow, type StreamingRow } from "../streamingRow";
import type { LiveTailStore } from "./liveTailStore";

function syncStreamingIntoTail(
  paneRows: readonly AcpmuxRow[],
  live: StreamingRow | undefined,
  tailStore: LiveTailStore,
  activeIds: Set<string>,
): void {
  const nextIds = new Set<string>();
  if (live) {
    for (let index = paneRows.length - 1; index >= 0; index -= 1) {
      const row = paneRows[index]!;
      if (row.id !== live.row.id) continue;
      if (row.text !== live.drawnText) break;
      const version = row.version + live.ahead;
      tailStore.upsertRow({ ...row, text: live.row.text, version }, true);
      nextIds.add(row.id);
      const stale = `${row.id}:${row.version}`;
      for (let below = index + 1; below < paneRows.length; below += 1) {
        const line = paneRows[below]!;
        if (line.kind === THINKING && line.quietKey === stale) {
          tailStore.upsertRow(
            { ...line, quietKey: `${row.id}:${version}`, version: line.version + live.ahead },
            true,
          );
          nextIds.add(line.id);
        }
      }
      break;
    }
  }
  const staleIds: string[] = [];
  for (const prevId of activeIds) {
    if (!nextIds.has(prevId)) staleIds.push(prevId);
  }
  if (staleIds.length > 0) tailStore.commitSettled(staleIds);
  activeIds.clear();
  for (const id of nextIds) activeIds.add(id);
}

export function useLiveRows(paneRows: readonly AcpmuxRow[], streams: boolean, tailStore: LiveTailStore) {
  const [livePulse] = useState(createLiveLinePulse);
  const paneRowsRef = useRef(paneRows);
  const activeTailIdsRef = useRef<Set<string> | null>(null);
  const getActiveIds = () => {
    if (activeTailIdsRef.current === null) activeTailIdsRef.current = new Set<string>();
    return activeTailIdsRef.current;
  };

  useLayoutEffect(() => {
    paneRowsRef.current = paneRows;
    const activeIds = getActiveIds();
    if (streams) {
      syncStreamingIntoTail(paneRows, streamingRow.get(), tailStore, activeIds);
    } else if (activeIds.size > 0) {
      tailStore.commitSettled([...activeIds]);
      activeIds.clear();
    }

    const stopPulse = livePulse.note(paneRows, streams ? lineHeardNow : undefined);
    if (streams) {
      drewThoughts(paneRows);
      drewHiddenRows(paneRows);
      drewLiveLine(paneRows);
      let activeId: string | undefined;
      let activeText: string | undefined;
      for (let index = paneRows.length - 1; index >= 0; index -= 1) {
        const row = paneRows[index]!;
        if (row.kind === "assistant" && row.streaming) {
          activeId = row.id;
          activeText = row.text;
          break;
        }
        if (row.kind === "user") break;
      }
      drewStreamingRow(activeId, activeText);
    }
    return stopPulse;
  }, [livePulse, paneRows, streams, tailStore]);

  useEffect(() => {
    if (!streams) return;
    const stopStream = streamingRow.subscribe(() => {
      syncStreamingIntoTail(paneRowsRef.current, streamingRow.get(), tailStore, getActiveIds());
    });
    const thoughts = liveThoughtHeard.subscribe(() => livePulse.heardChunk());
    const calls = liveCallLineHeard.subscribe(() => livePulse.heardChunk());
    return () => {
      stopStream();
      thoughts();
      calls();
    };
  }, [livePulse, streams, tailStore]);

  return { rows: paneRows, livePulse };
}

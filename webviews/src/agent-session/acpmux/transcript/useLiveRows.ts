// The rows a live transcript draws, and what it tells the pane it drew: the streaming reply's newer
// text when the pane has not redrawn (streamingRow.ts), the live line's pulse, and the fast-path
// marks (`drew*`). One hook, so every list that draws a live chat keeps the same contract with the pane.

import { useCallback, useEffect, useLayoutEffect, useMemo, useState } from "react";
import { createLiveLinePulse } from "../conversation/liveLinePulse";
import { noteKeptPrefix } from "../conversation/prefixFlatMap";
import { THINKING } from "../conversation/turns";
import { drewHiddenRows } from "../hiddenReply";
import { drewLiveLine, liveCallLineHeard } from "../liveCallLine";
import { drewThoughts, lineHeardNow, liveThoughtHeard } from "../liveThought";
import type { AcpmuxRow } from "../model";
import { drewStreamingRow, useStreamingRowCatchUp } from "../streamingRow";

export type MountedRowRange = { readonly first: number; readonly last: number };

export function useLiveRows(paneRows: readonly AcpmuxRow[], streams: boolean) {
  // The streaming reply's newer text when the pane has not redrawn (streamingRow.ts): that row only,
  // in place, version advanced by the chunks it is ahead. `catchUp` takes the newest chunk into a
  // synchronous render the list runs anyway.
  const { live, catchUp } = useStreamingRowCatchUp(streams);
  const rows = useMemo(() => {
    if (!streams || !live) return paneRows;
    for (let index = paneRows.length - 1; index >= 0; index -= 1) {
      const row = paneRows[index]!;
      if (row.id !== live.row.id) continue;
      if (row.text !== live.drawnText) return paneRows;
      const next = paneRows.slice();
      noteKeptPrefix(next, paneRows, index);
      const version = row.version + live.ahead;
      next[index] = { ...row, text: live.row.text, version };
      // The live line stays quiet while the reply's text moves (turns.ts `quietKey`: reply id and version);
      // it moves with the newer version here.
      const stale = `${row.id}:${row.version}`;
      for (let below = index + 1; below < next.length; below += 1) {
        const line = next[below]!;
        if (line.kind === THINKING && line.quietKey === stale)
          next[below] = {
            ...line,
            quietKey: `${row.id}:${version}`,
            version: line.version + live.ahead,
          };
      }
      return next;
    }
    return paneRows;
  }, [paneRows, live, streams]);
  // The live line hears each pass's chunk and event; its frame draws only when what it shows changes
  // (conversation/liveLinePulse.ts). After the line's own effects, so a line mounted this pass listens.
  const [livePulse] = useState(createLiveLinePulse);
  // A thought's chunk drawn without the pane renders neither pane nor transcript (liveThought.ts):
  // the line hears it from that store (`lineHeardNow`).
  useLayoutEffect(() => livePulse.note(rows, streams ? lineHeardNow : undefined), [livePulse, rows, streams]);
  useEffect(() => {
    if (!streams) return;
    const thoughts = liveThoughtHeard.subscribe(() => livePulse.heardChunk());
    const calls = liveCallLineHeard.subscribe(() => livePulse.heardChunk());
    return () => {
      thoughts();
      calls();
    };
  }, [livePulse, streams]);
  // What this transcript drew of the streaming reply and running turn's thoughts. Row frames are
  // virtualized, so only mounted ids have live-row consumers that can receive a bypass update. The
  // full rows still go to the bookkeeping APIs for fold and turn shape semantics.
  const markRowsDrawn = useCallback(
    (mountedRanges: readonly MountedRowRange[]) => {
      if (!streams) return;
      const mountedIds = new Set<string>();
      for (const { first, last } of mountedRanges)
        for (let index = first; index < last && index < rows.length; index += 1) mountedIds.add(rows[index]!.id);

      drewThoughts(paneRows, mountedIds);
      drewHiddenRows(paneRows, mountedIds);
      for (let index = paneRows.length - 1; index >= 0; index -= 1) {
        const row = paneRows[index]!;
        if (row.kind === "assistant" && row.streaming) {
          drewStreamingRow(mountedIds.has(row.id) ? row.id : undefined, mountedIds.has(row.id) ? row.text : undefined);
          break;
        }
        if (row.kind === "user") {
          drewStreamingRow(undefined, undefined);
          break;
        }
      }
      drewLiveLine(rows, mountedIds);
    },
    [paneRows, rows, streams],
  );
  return { rows, livePulse, catchUp, markRowsDrawn };
}

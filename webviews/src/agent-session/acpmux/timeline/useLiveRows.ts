// Live transcript row subscription bridge: overlays the streaming reply chunk onto the latest row
// and reports drawn state back to the pane's fast-path stores.
import { useEffect, useLayoutEffect, useState } from "react";
import { createLiveLinePulse } from "../conversation/liveLinePulse";
import { THINKING } from "../conversation/turns";
import { drewHiddenRows } from "../hiddenReply";
import { drewLiveLine, liveCallLineHeard } from "../liveCallLine";
import { drewThoughts, lineHeardNow, liveThoughtHeard } from "../liveThought";
import type { AcpmuxRow } from "../model";
import { drewStreamingRow, useStreamingRowCatchUp } from "../streamingRow";

function overlayStreamingRow(
  paneRows: readonly AcpmuxRow[],
  live: ReturnType<typeof useStreamingRowCatchUp>["live"],
  streams: boolean,
): readonly AcpmuxRow[] {
  if (!streams || !live) return paneRows;
  for (let index = paneRows.length - 1; index >= 0; index -= 1) {
    const row = paneRows[index]!;
    if (row.id !== live.row.id) continue;
    if (row.text !== live.drawnText) return paneRows;
    const next = paneRows.slice();
    const version = row.version + live.ahead;
    next[index] = { ...row, text: live.row.text, version };
    const stale = `${row.id}:${row.version}`;
    for (let below = index + 1; below < next.length; below += 1) {
      const line = next[below]!;
      if (line.kind === THINKING && line.quietKey === stale) {
        next[below] = {
          ...line,
          quietKey: `${row.id}:${version}`,
          version: line.version + live.ahead,
        };
      }
    }
    return next;
  }
  return paneRows;
}

export function useLiveRows(paneRows: readonly AcpmuxRow[], streams: boolean) {
  const { live, catchUp } = useStreamingRowCatchUp(streams);
  const rows = overlayStreamingRow(paneRows, live, streams);

  const [livePulse] = useState(createLiveLinePulse);

  // External non-React fast-path stores (live line pulse, hidden/thought/streaming draw acks).
  useLayoutEffect(() => {
    const stopPulse = livePulse.note(rows, streams ? lineHeardNow : undefined);
    if (streams) {
      drewThoughts(paneRows);
      drewHiddenRows(paneRows);
      drewLiveLine(rows);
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
  }, [livePulse, paneRows, rows, streams]);

  useEffect(() => {
    if (!streams) return;
    const thoughts = liveThoughtHeard.subscribe(() => livePulse.heardChunk());
    const calls = liveCallLineHeard.subscribe(() => livePulse.heardChunk());
    return () => {
      thoughts();
      calls();
    };
  }, [livePulse, streams]);

  return { rows, livePulse, catchUp };
}

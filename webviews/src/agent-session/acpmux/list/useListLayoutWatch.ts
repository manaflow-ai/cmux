// The layout watcher (conversation/layoutWatch.ts) on the anchored list: a warn-only detector of
// rows that move with no cause. It runs in a dev build, with the perf watch, or when asked
// (`localStorage["cmux.layoutWatch"]`), so a shipped chat pays nothing for it.
//
// `declare` tells the watcher of a disclosure before its change: the rows under its row may move
// while the fold plays, and its row stays on its pixel. It does nothing while no watch runs.

import { useCallback, useEffect, useLayoutEffect, useRef } from "react";
import { FOLD_HOLD_MIN_MS, FOLD_SETTLE_MS } from "../conversation/foldAnchor";
import { expect, layoutWatchWanted, startLayoutWatch } from "../conversation/layoutWatch";
import type { AcpmuxRow } from "../model";
import { acpmuxPerf } from "../perf";

const EMPTY_IDS: string[] = [];

export function useListLayoutWatch(
  scroller: React.RefObject<HTMLElement | null>,
  view: { rows: readonly AcpmuxRow[]; working: boolean },
): (anchorRow: string) => void {
  const now = useRef(view);
  useLayoutEffect(() => {
    now.current = view;
  });
  const watching = useRef(false);
  useEffect(() => {
    const node = scroller.current;
    if (!node || !layoutWatchWanted(acpmuxPerf.enabled)) return;
    watching.current = true;
    const stop = startLayoutWatch(node, {
      // A growing last row is no move while a turn streams.
      streaming: () => now.current.working,
      lastRowId: () => now.current.rows.at(-1)?.id,
      onFlag: () => acpmuxPerf.render("layout.unexplained_shifts"),
      overlay: true,
    });
    return () => {
      watching.current = false;
      stop();
    };
  }, [scroller]);
  return useCallback((anchorRow: string) => {
    if (!watching.current) return;
    const rows = now.current.rows;
    let at = -1;
    for (let i = 0; i < rows.length; i += 1) {
      if (rows[i]!.id === anchorRow) {
        at = i;
        break;
      }
    }
    let afterIds: string[] = EMPTY_IDS;
    if (at >= 0 && at + 1 < rows.length) {
      afterIds = [];
      for (let i = at + 1; i < rows.length; i += 1) afterIds.push(rows[i]!.id);
    }
    expect("disclosure", {
      rows: afterIds,
      anchorRow,
      ms: FOLD_HOLD_MIN_MS + FOLD_SETTLE_MS,
    });
  }, []);
}

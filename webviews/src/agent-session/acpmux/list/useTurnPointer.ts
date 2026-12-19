// The pointed turn on the anchored list: a turn's footer (TurnFooter) shows for the turn the reader
// points at, from after its prompt to its footer. The mark is `data-turn-revealed` on the footer's
// mounted row, written to the node, so a hover renders nothing (VirtualTranscript.tsx `pointAt`,
// `markTurns`).

import { useCallback, useLayoutEffect, useRef } from "react";
import { cssEscape } from "../../../cssEscape";
import { turnFooterFrom } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { useCommittedEvent } from "../useCommittedEvent";
import type { RowWindow } from "./listPlacement";

/// Returns the thread's pointer handler: `target` is what the pointer is over, null once it left.
export function useTurnPointer(
  thread: React.RefObject<HTMLElement | null>,
  rows: readonly AcpmuxRow[],
  mounted: RowWindow,
): (target: EventTarget | null) => void {
  /// Footer of the turn the pointer is over (a turnSummary row's id).
  const pointedTurn = useRef<string | undefined>(undefined);
  /// Pointerover bubbles from every descendant: a move between spans of one row looks for no footer again.
  const pointedRow = useRef<string | undefined>(undefined);
  /// The rows the footer was found in: one can appear, or stop being the last turn's, under a still pointer.
  const pointedRows = useRef<readonly AcpmuxRow[] | undefined>(undefined);
  /// The row that carries the mark: a commit that leaves it so costs one check, not a pass over every row.
  const marked = useRef<HTMLElement | null>(null);
  const markTurns = useCallback(() => {
    const id = pointedTurn.current;
    const now = marked.current;
    if (now ? now.isConnected && now.dataset.rowId === id && now.hasAttribute("data-turn-revealed") : id === undefined)
      return;
    now?.removeAttribute("data-turn-revealed");
    marked.current = null;
    const host = thread.current;
    if (id === undefined || !host) return;
    const row = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(id)}"]`);
    row?.setAttribute("data-turn-revealed", "");
    marked.current = row;
  }, [thread]);
  // Check the one cached node after every commit: repairing one dropped attribute is constant work, not a row scan.
  useLayoutEffect(markTurns);
  return useCommittedEvent((target: EventTarget | null) => {
    const row = target instanceof Element ? target.closest<HTMLElement>(".acpmux-row") : null;
    const rowId = row?.dataset.rowId;
    if (rowId === pointedRow.current && rows === pointedRows.current) return;
    pointedRow.current = rowId;
    pointedRows.current = rows;
    const from = row ? Number(row.getAttribute("aria-posinset")) - 1 : -1;
    // A prompt shows its own row, never its turn's too: one action row at a time.
    const footer = from >= 0 && rows[from] && rows[from].kind !== "user" ? turnFooterFrom(rows, from) : undefined;
    if (footer === pointedTurn.current) return;
    pointedTurn.current = footer;
    markTurns();
  });
}

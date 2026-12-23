// Find in Chat's state (cx-ncc.86): it lives here, under the pane, so a keystroke in the find bar
// renders the transcript alone, not the composer and header beside it. The pane's page actions
// reach it through `findRef`.
import { setStreamingRowBlocked } from "../streamingRow";
import { type ReactNode, type RefObject, useEffect, useLayoutEffect } from "react";
import type { AcpmuxRow } from "../model";
import { type ChatFind, type FindViewportAnchor, isFindRow, useChatFind } from "./chatFind";
import { hiddenRowFolds } from "./turns";
import { setFindNow } from "../metalRows/findNow";

export function ChatFindScope({
  rows,
  shown,
  openFold,
  showHeld,
  readAnchor,
  findRef,
  children,
}: {
  /// What Find searches: the chat's rows, or the subagent's the transcript shows.
  rows: readonly AcpmuxRow[];
  /// What the transcript draws, so a match in a closed "Worked for" opens it; undefined in a
  /// subagent's view, which has no folds.
  shown: readonly AcpmuxRow[] | undefined;
  openFold: (fold: string) => void;
  /// Puts a row back that the pane holds out of the transcript while the reader is scrolled up
  /// (turnEndHold.ts `rowsToHold`), so a match in it can be shown.
  showHeld?: (rowId: string) => void;
  /// Reads the transcript's viewport anchor when starting a search (`null` = following at latest).
  readAnchor?: () => FindViewportAnchor | null | undefined;
  findRef: RefObject<ChatFind | undefined>;
  children: (find: ChatFind) => ReactNode;
}) {
  const find = useChatFind(rows, { readAnchor, shownRows: shown });
  findRef.current = find;
  // While Find is open it searches the pane's rows, so a streamed chunk draws through the pane
  // (streamingRow.ts) and new text is found as it comes.
  useLayoutEffect(() => {
    setStreamingRowBlocked(find.open, "find");
    return () => setStreamingRowBlocked(false, "find");
  }, [find.open]);
  useLayoutEffect(() => setFindNow(find), [find]);
  // A view without the transcript (New Tab, replay) has no Find; the page actions then do nothing.
  useEffect(
    () => () => {
      findRef.current = undefined;
      setFindNow(undefined);
    },
    [findRef],
  );
  // A match in a turn's closed "Worked for" opens it, so the transcript draws the row. Before
  // paint, so the transcript scrolls to the match in the same frame.
  const target = find.open ? find.matches[find.active] : undefined;
  useLayoutEffect(() => {
    if (!target || !shown || shown.some((row) => isFindRow(row, target.rowId))) return;
    showHeld?.(target.rowId);
    // Its turn's fold and the message run inside it (turns.ts hiddenRowFolds).
    for (const fold of hiddenRowFolds(rows, shown, target.rowIndex)) openFold(fold);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a new current match opens its fold once
  }, [target?.rowId, target?.occurrence]);
  return children(find);
}

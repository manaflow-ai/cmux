// Find in Chat's state (cx-ncc.86): it lives here, under the pane, so a keystroke in the find bar
// renders the transcript alone, not the composer and header beside it. The pane's page actions
// reach it through `findRef`.
import { setStreamingRowBlocked } from "../streamingRow";
import { type ReactNode, type RefObject, useEffect, useLayoutEffect, useRef } from "react";
import type { AcpmuxRow } from "../model";
import { type ChatFind, type FindViewportAnchor, isFindRow, useChatFind } from "./chatFind";
import { hiddenRowFolds } from "./turns";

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
  useLayoutEffect(() => {
    findRef.current = find;
  }, [findRef, find]);
  // While Find is open it searches the pane's rows, so a streamed chunk draws through the pane
  // (streamingRow.ts) and new text is found as it comes.
  useLayoutEffect(() => {
    setStreamingRowBlocked(find.open, "find");
    return () => setStreamingRowBlocked(false, "find");
  }, [find.open]);
  // A view without the transcript (New Tab, replay) has no Find; the page actions then do nothing.
  useEffect(
    () => () => {
      findRef.current = undefined;
    },
    [findRef],
  );
  // A match in a turn's closed "Worked for" opens it, so the transcript draws the row. Before
  // paint, so the transcript scrolls to the match in the same frame.
  const target = find.open ? find.matches[find.active] : undefined;
  const targetRowId = target?.rowId;
  const targetOccurrence = target?.occurrence;
  const revealStateRef = useRef({ target, rows, shown, showHeld, openFold });
  useLayoutEffect(() => {
    revealStateRef.current = { target, rows, shown, showHeld, openFold };
  });
  useLayoutEffect(() => {
    const {
      target: activeTarget,
      rows: activeRows,
      shown: activeShown,
      showHeld: activeShowHeld,
      openFold: activeOpenFold,
    } = revealStateRef.current;
    if (!activeTarget || !activeShown || activeShown.some((row) => isFindRow(row, activeTarget.rowId))) return;
    activeShowHeld?.(activeTarget.rowId);
    // Its turn's fold and the message run inside it (turns.ts hiddenRowFolds).
    for (const fold of hiddenRowFolds(activeRows, activeShown, activeTarget.rowIndex)) activeOpenFold(fold);
  }, [targetRowId, targetOccurrence]);
  return children(find);
}

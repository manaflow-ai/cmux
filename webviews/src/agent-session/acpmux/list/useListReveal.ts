// What brings a row into the anchored list's view from code: Find in Chat's current match and a row
// reveal (a `?message=` link, the running line's count, the unread line's return). The rules are the
// shipped list's (VirtualTranscript.tsx `findTargetMoves`, `revealMoves`): a new target goes a third
// down the view unless it is whole in view already, what holds it opens, and the view stays there.
// Every move is the engine's (`scrollToRow`, `stay`, `showPart`).

import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import {
  type ChatFind,
  type FindRevealTarget,
  clearFindHighlights,
  findMemberRowId,
  findRowIndex,
  foldFind,
  paintFindHighlights,
  rowHolds,
} from "../conversation/chatFind";
import type { AcpmuxRow } from "../model";
import {
  FIND_REVEAL_FRAMES,
  FIND_REVEAL_MAX_FRAMES,
  FIND_REVEAL_MS,
  FIND_REVEAL_STILL_FRAMES,
  findActiveRange,
  scrollRangeInBoxes,
} from "../transcript/findReveal";
import { useCommittedEvent } from "../useCommittedEvent";
import { useHeldPer } from "../useHeldPer";
import type { ListEngine } from "./listEngine";
import type { RowWindow } from "./listPlacement";

/// The row a reveal asks for (VirtualTranscript's `reveal` prop).
export type RowReveal = { rowId: string; key: number; toolId: string; land?: true };

/// How far down the view a revealed row or match goes: a third of the view's height.
const down = (viewHeight: number) => viewHeight / 3;

/// Find in Chat on the anchored list: highlights the query in the mounted rows on every commit, and
/// brings a new current match into view. Returns what the rows read to open the part that holds the
/// match (`FindReveal`), and `leave`: another jump took the view, so the hold on the match ends.
export function useListFind(
  engine: Pick<ListEngine, "untilInput" | "jumps" | "following" | "shows" | "stay" | "scrollToRow" | "showPart">,
  scroller: React.RefObject<HTMLElement | null>,
  view: { rows: readonly AcpmuxRow[]; find: ChatFind | undefined; viewHeight: number; window: RowWindow },
): { findReveal: FindRevealTarget | undefined; leave: () => void } {
  const { rows, find, viewHeight, window: mounted } = view;
  const query = find?.open ? (find.settledQuery ?? find.query) : "";
  const target = find?.matches[find.active];
  const targetRowId = target?.rowId;
  const occurrence = target?.occurrence;
  // Find matches the chat's rows; the list draws a match's row (or its copy in an open fold) once its
  // fold is open.
  const index = targetRowId !== undefined ? findRowIndex(rows, targetRowId, rowHolds({ needle: query })) : -1;
  const drawnId = rows[index]?.id;
  const drawnCard = Boolean(rows[index]?.ended);
  // Pending and delivered notice batches keep the matched member for disclosure and highlighting.
  const matchRowId = findMemberRowId(rows[index], targetRowId);
  const inGroup = matchRowId !== undefined;
  const paintedId = matchRowId ?? drawnId;
  const targetKey =
    targetRowId !== undefined && occurrence !== undefined && query && drawnId !== undefined
      ? `${paintedId}:${drawnId}:${drawnCard}:${occurrence}:${query}`
      : undefined;
  // A group or call opening to show the match asks for a render, so the highlights see its text.
  const [revealed, setRevealed] = useState(0);
  // Keyed on what it names, not the match object (new on each update while Find is open), which would
  // reopen every group the reader closed.
  const findReveal = useMemo(
    () =>
      drawnId !== undefined && query
        ? {
            rowId: drawnId,
            card: drawnCard,
            needle: foldFind(query),
            repaint: () => setRevealed((count) => count + 1),
            ...(matchRowId !== undefined ? { matchRowId } : {}),
          }
        : undefined,
    [drawnId, drawnCard, query, matchRowId],
  );
  /// The target key whose match is still being brought into view, and that hold's number (0: not begun).
  const revealing = useRef<string | undefined>(undefined);
  const hold = useRef(0);
  const holds = useRef(0);
  const frame = useRef<number | undefined>(undefined);
  const visibilityStop = useRef<(() => void) | undefined>(undefined);
  const stopVisibility = () => {
    visibilityStop.current?.();
    visibilityStop.current = undefined;
  };
  const cancelFrame = () => {
    if (frame.current !== undefined) {
      cancelAnimationFrame(frame.current);
      frame.current = undefined;
    }
  };
  /// Holds until the reader's next input: from then the match is theirs to leave.
  const wanted = useRef<(() => boolean) | undefined>(undefined);
  useLayoutEffect(() => {
    wanted.current = engine.untilInput();
  }, [engine, targetRowId, occurrence, query]);
  /// The engine's count of jumps after Find's own last one: a higher count is another feature's jump
  /// (a link's reveal, a rail jump), which takes the view, so the hold on the match ends.
  const own = useRef(0);
  const targetMoves = useCommittedEvent(() => {
    revealing.current = targetKey;
    hold.current = 0;
    cancelFrame();
    stopVisibility();
    own.current = engine.jumps;
    if (!targetKey || drawnId === undefined || !wanted.current?.()) return;
    // Find chooses the reader's new place: a match in view stops the view following where it is.
    if (engine.shows(drawnId)) engine.stay();
    else engine.scrollToRow(drawnId, down(viewHeight));
    own.current = engine.jumps;
  });
  // Only a new target scrolls, not a layout change.
  useLayoutEffect(() => targetMoves(), [targetMoves, targetKey]);
  /// Brings the drawn match in: inner scrollers first (a command's output scrolls on its own), then
  /// the list. Returns where the match lies in the list's content.
  const showMatch = useCommittedEvent((range: Range) => {
    const node = scroller.current;
    if (!node || isPageHidden(node.ownerDocument)) return undefined;
    if (range.getBoundingClientRect().height > 0) scrollRangeInBoxes(node, range);
    const at = engine.showPart(range, down(viewHeight));
    own.current = engine.jumps;
    return at;
  });
  /// The hold on a match lasts until the reader's own scroll, click or key, or another jump from code
  /// (to the latest row, to a row a link or the rail names).
  /// Another jump took the view since Find's own.
  const taken = useCommittedEvent(() => engine.jumps !== own.current);
  const held = useCommittedEvent(() => Boolean(wanted.current?.()) && !engine.following && !taken());
  useLayoutEffect(() => {
    const node = scroller.current;
    if (!node) return;
    if (!query) return clearFindHighlights();
    const current = paintFindHighlights(
      node,
      query,
      targetRowId !== undefined && occurrence !== undefined && drawnId !== undefined
        ? { rowId: paintedId!, card: inGroup ? false : drawnCard, occurrence }
        : undefined,
    );
    if (!current || revealing.current !== targetKey || !wanted.current?.()) return;
    // The match is left where the other jump put the view.
    if (taken()) return void (revealing.current = undefined);
    // A match in a closed group is drawn before the group opens (no size) and moves as opened parts
    // measure, so it is kept in view for a while once drawn.
    if (!hold.current) {
      const opened = (hold.current = ++holds.current);
      const doc = node.ownerDocument;
      let elapsed = 0;
      let resumedAt = isPageHidden(doc) ? undefined : performance.now();
      let frames = 0;
      let still = 0;
      let placed: number | undefined;
      const pauseHold = () => {
        if (resumedAt !== undefined) {
          elapsed += performance.now() - resumedAt;
          resumedAt = undefined;
        }
        if (frame.current !== undefined) {
          cancelAnimationFrame(frame.current);
          frame.current = undefined;
        }
      };
      const resumeHold = () => {
        if (hold.current !== opened || isPageHidden(doc) || frame.current !== undefined) return;
        if (resumedAt === undefined) resumedAt = performance.now();
        frame.current = requestAnimationFrame(tick);
      };
      const tick = () => {
        frame.current = undefined;
        if (hold.current !== opened) return;
        if (!held()) {
          stopVisibility();
          revealing.current = undefined;
          return;
        }
        if (isPageHidden(doc)) {
          pauseHold();
          return;
        }
        // A move with no render (a block that grew) is brought back here, not only on a commit.
        const range = findActiveRange();
        const at = range && showMatch(range);
        still = at !== undefined && placed !== undefined && Math.abs(at - placed) < 0.5 ? still + 1 : 0;
        placed = at;
        const totalElapsed = elapsed + (resumedAt === undefined ? 0 : performance.now() - resumedAt);
        const settled =
          frames >= FIND_REVEAL_FRAMES && totalElapsed >= FIND_REVEAL_MS && still >= FIND_REVEAL_STILL_FRAMES;
        frames += 1;
        if (settled || frames >= FIND_REVEAL_MAX_FRAMES) {
          stopVisibility();
          revealing.current = undefined;
        } else {
          resumeHold();
        }
      };
      cancelFrame();
      stopVisibility();
      visibilityStop.current = onPageVisibilityChange((hidden) => {
        if (hold.current !== opened) {
          stopVisibility();
          return;
        }
        if (hidden) pauseHold();
        else resumeHold();
      }, doc);
      if (!isPageHidden(doc)) resumeHold();
    }
    showMatch(current);
    // Rows are immutable snapshots, so their identity changes when streamed text or a revealed fold
    // changes. The mounted window catches rows that enter or leave.
  }, [
    scroller,
    showMatch,
    held,
    taken,
    drawnCard,
    drawnId,
    query,
    occurrence,
    targetRowId,
    inGroup,
    mounted,
    paintedId,
    revealed,
    rows,
    targetKey,
  ]);
  useEffect(
    () => () => {
      clearFindHighlights();
      if (frame.current !== undefined) cancelAnimationFrame(frame.current);
      stopVisibility();
    },
    [],
  );
  const [leave] = useState(() => () => {
    revealing.current = undefined;
    hold.current = 0;
  });
  return { findReveal, leave };
}

/// A row reveal on the anchored list: the row named by `reveal` goes a third down the view once it is
/// drawn, unless it is whole in view already. Returns what the rows read to open the run that holds
/// the reveal's call, once per reveal key.
export function useListReveal(
  engine: Pick<ListEngine, "untilInput" | "following" | "shows" | "scrollToRow">,
  view: { rows: readonly AcpmuxRow[]; reveal: RowReveal | undefined; viewHeight: number },
): FindRevealTarget | undefined {
  const { rows, reveal, viewHeight } = view;
  const index = reveal ? findRowIndex(rows, reveal.rowId, rowHolds({ toolId: reveal.toolId })) : -1;
  const key = reveal?.key;
  const drawn = index >= 0;
  // One reveal per key, once its row is drawn.
  const countReveal = useHeldPer(`${key}:${drawn}`, () =>
    reveal && drawn
      ? { rowId: rows[index]!.id, card: false, needle: "", toolId: reveal.toolId, repaint: () => {} }
      : undefined,
  );
  /// Holds until the reader's next input after the reveal was asked for: a row that is drawn later
  /// moves no reader who scrolled meanwhile.
  const wanted = useRef<(() => boolean) | undefined>(undefined);
  useLayoutEffect(() => {
    wanted.current = engine.untilInput();
  }, [engine, key]);
  const moves = useCommittedEvent(() => {
    const id = rows[index]?.id;
    if (id === undefined || !wanted.current?.()) return;
    // A return to the unread line opens there only for a view at the latest row.
    if (reveal?.land && !engine.following) return;
    if (engine.shows(id)) return;
    // The reader asked for this row: the view stops following, or the run opening below would pull
    // it back to the latest line.
    engine.scrollToRow(id, down(viewHeight));
  });
  // Only a new reveal scrolls, not a layout change.
  useLayoutEffect(() => moves(), [moves, key, drawn]);
  return countReveal;
}

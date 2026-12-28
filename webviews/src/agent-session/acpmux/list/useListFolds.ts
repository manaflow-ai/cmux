// The anchored list's folds: what moves when the reader opens or closes something in a row, and when
// a turn ends. The engine keeps the view (`ListEngine.holdRow`: the line the reader toggled stays
// where it was pressed, until its change is drawn and its fold is over, as conversation/foldAnchor.ts
// times the shipped list's hold); the rows' own motions are the shipped ones, played on the row nodes with
// `translate` and `opacity` only, so no height the engine reads changes:
// - a "Worked for" line or a subagent group the reader toggles slides the rows under it and fades the
//   rows it reveals or hides (conversation/turnFold.ts);
// - any other disclosure plays the rows under its row from where they were drawn (conversation/rowFlip.ts);
// - a turn's end folds its work into "Worked for" in one motion (conversation/turnEndFold.ts).
// A collapsible's header asks to be held with `ANCHORED_COLLAPSE_EVENT` (conversation/useAnchoredCollapse.ts).
// This list answers it: unanswered, the header moves the scroller itself.

import React, {
  createElement,
  useCallback,
  useEffect,
  useInsertionEffect,
  useState,
  useLayoutEffect,
  useRef,
} from "react";
import { MOTION_MS } from "../../../motion/scale.generated";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { pageAway } from "../../shared/pageReveal";
import { foldMotion, foldMs } from "../conversation/fold";
import {
  ANCHORED_COLLAPSE_EVENT,
  FOLD_HOLD_MIN_MS,
  FOLD_SETTLE_MS,
  type FoldAnchor,
  clickFold,
  foldHoldTarget,
  foldToggleAt,
  holdFold,
  notePlacement,
} from "../conversation/foldAnchor";
import { isRegroupHold } from "../conversation/keepOpenedLineModel";
import { type RowFlip, captureRowFlip, endRowFlip, playRowFlip } from "../conversation/rowFlip";
import { type RunDisclosure } from "../conversation/transcriptDisclosureModel";
import {
  type TurnEndCapture,
  type TurnEndFold,
  captureTurnEnd,
  endsTurn,
  playTurnEnd,
  settleTurnEnd,
} from "../conversation/turnEndFold";
import {
  type IndexedPlacedRows,
  type TurnFold,
  settleTurnFold,
  startTurnFold,
  sweepFoldCopies,
  watchTurnFold,
} from "../conversation/turnFold";
import { foldCovers } from "../conversation/turns";
import { deliberateClick } from "../conversation/useAnchoredCollapse";
import { type Folds } from "../conversation/viewFolds";
import { type LayoutGeometry } from "../conversationGeometry";
import { noteFoldCopyOrphan } from "../flickerLog";
import { fillRef } from "../heldFlag";
import type { AcpmuxRow } from "../model";
import { BeforeCommit } from "./BeforeCommit";
import type { HoldWait } from "./listEngine";

/// The engine as this file reads it.
type FoldView = {
  holdRow(id: string, line?: HTMLElement, at?: number, wait?: HoldWait): void;
  row(id: string): AcpmuxRow | undefined;
  node(id: string): HTMLElement | undefined;
  placed(): { rows: readonly AcpmuxRow[]; geometry: LayoutGeometry } | undefined;
  readonly following: boolean;
  readonly holding: boolean;
};

/// The motions playing on the thread's rows. A render reads and writes none of it.
class FoldMotions {
  /// A "Worked for" the reader toggled while its rows slide and fade, and the drawn copies of rows a close hid.
  fold: TurnFold | undefined;
  readonly ghosts = new Set<HTMLElement>();
  /// The rows drawn when a turn ended, read before its commit, and the fold that plays from them.
  capture: TurnEndCapture | undefined;
  end: TurnEndFold | undefined;
  /// The rows under a disclosure, playing to where the list places them, and the timer that ends it.
  flip: RowFlip | undefined;
  flipTimer: ReturnType<typeof setTimeout> | undefined;
  /// The row a click on a fold toggle already holds, for the rest of that click's task, and the
  /// control clicked: its state says when the change is drawn.
  clicked: string | undefined;
  clickedToggle: HTMLElement | undefined;
  /// The last line held here, as foldAnchor.ts keeps it: where it was pressed, and what it waits for.
  held: FoldAnchor | undefined;

  /// `copy`: whether the rows last handed over were a copy drawn before the chat's attach answered.
  constructor(public copy: boolean) {}
}

/// What a turn's end is read from: one commit's rows.
export type TurnRows = { rows: readonly AcpmuxRow[]; sessionId: string | undefined; rowsAreCopy: boolean };

export type ListFoldProps = {
  rows: readonly AcpmuxRow[];
  sessionId: string | undefined;
  expanded: Folds;
  onToggleActivity: (id: string, covers?: readonly string[]) => void;
  /// Set by the pane when the next rows close a "Worked for" held open while the reader was scrolled up.
  heldWorkedClosing: React.MutableRefObject<boolean> | undefined;
  /// The rows are a copy drawn before the chat's attach answered: a turn that ends in them draws in place.
  rowsAreCopy: boolean;
  /// Tells the layout watcher of a disclosure in a row, before its change (useListLayoutWatch.ts).
  declareMove?: (anchorRow: string) => void;
};

/**
 * The list's folds. Call it after the effect that hands the engine each commit's frame: a turn's end
 * then plays from the rows as that commit placed them.
 *
 * `toggleRow` is the rows' `onToggleActivity`, `runDisclosure` the shell's, `foldOpening` says whether
 * a reader-opened "Worked for" reveals rows now, and `watch` is an element to draw beside the shell:
 * it reads the rows a turn's end replaces.
 */
export function useListFolds(
  engine: FoldView,
  parts: {
    scroller: React.RefObject<HTMLElement | null>;
    thread: React.RefObject<HTMLElement | null>;
    /// Filled with what the engine's `placed` event calls: the rows under a disclosure play from there.
    placed: React.MutableRefObject<(() => void) | undefined>;
  },
  props: ListFoldProps,
) {
  const { scroller: scrollerRef, thread: threadRef, placed: placedRef } = parts;
  const { rows, sessionId, rowsAreCopy } = props;
  // Held in a ref, made once: effects and handlers write it, and a render reads none of it.
  const motions = useRef<FoldMotions>(null!);
  if (motions.current === null) motions.current = new FoldMotions(rowsAreCopy);
  const now = useRef(props);
  useLayoutEffect(() => {
    now.current = props;
  });

  // ---- The rows under a disclosure --------------------------------------------------------------

  const endFlip = useCallback(() => {
    clearTimeout(motions.current.flipTimer);
    motions.current.flipTimer = undefined;
    endRowFlip(motions.current.flip);
    motions.current.flip = undefined;
  }, [motions]);
  /// Reads where the rows under row `id` are drawn, before what the reader toggled in it changes.
  const captureFlip = useCallback(
    (id: string) => {
      endFlip();
      now.current.declareMove?.(id);
      const host = threadRef.current;
      const anchor = engine.node(id);
      if (!host || !anchor || !(foldMs(anchor) > 0)) return;
      const at = Number(anchor.getAttribute("aria-posinset"));
      const under: HTMLElement[] = [];
      for (const row of host.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]"))
        if (Number(row.getAttribute("aria-posinset")) > at) under.push(row);
      motions.current.flip = captureRowFlip(anchor, under, {
        now: performance.now(),
        ms: MOTION_MS.micro,
        easing: foldMotion.easing(anchor),
      });
      // The disclosure's transition is over by then, whatever was placed in it.
      if (motions.current.flip) motions.current.flipTimer = setTimeout(endFlip, FOLD_HOLD_MIN_MS + FOLD_SETTLE_MS);
    },
    [engine, motions, threadRef, endFlip],
  );
  /// The engine placed the rows: the ones under a disclosure play from where they were drawn. A
  /// fold that moves rows itself lands the flip at once, so no row plays two motions.
  const placed = useCallback(() => {
    const flip = motions.current.flip;
    if (!flip) return;
    const folding =
      motions.current.fold !== undefined || (motions.current.end !== undefined && motions.current.end.done !== true);
    if (!folding && playRowFlip(flip, performance.now())) return;
    endFlip();
  }, [motions, endFlip]);
  useLayoutEffect(() => {
    fillRef(placedRef, placed);
    return () => fillRef(placedRef, undefined);
  }, [placedRef, placed]);

  // ---- The reader's toggles ---------------------------------------------------------------------

  /// The rows as the engine places them now, as a fold reads them.
  const placedRows = useCallback((): IndexedPlacedRows | undefined => {
    const now = engine.placed();
    if (!now) return undefined;
    const { rows: shown, geometry } = now;
    return { count: Math.min(shown.length, geometry.count), idAt: (index) => shown[index]?.id, geometry };
  }, [engine]);
  /// The reader's toggle of a row that opens or closes other rows ("Worked for", a subagent group):
  /// the row holds its place, and the motion starts from the rows as drawn now, before the pane toggles it.
  const toggleRow = useCallback(
    (id: string) => {
      const host = threadRef.current;
      settleTurnFold(host, motions.current.fold, motions.current.ghosts);
      // This fold moves the rows itself: the flip read at the click lands first, and so does a turn's
      // end still folding, so the reader's fold starts from the drawn rows.
      endFlip();
      settleTurnEnd(host, motions.current.end);
      motions.current.end = undefined;
      // A click on the line already holds it where it was pressed, until its change is drawn.
      if (motions.current.clicked !== id) engine.holdRow(id);
      const clicked = engine.row(id);
      const from = placedRows();
      const opening = !(clicked?.foldOpen ?? now.current.expanded.has(id));
      const fold = from ? startTurnFold(host, id, opening, from, now.current.sessionId) : undefined;
      motions.current.fold = fold;
      if (fold && host)
        watchTurnFold(
          fold,
          host,
          () => ({ placed: placedRows() ?? from!, sessionId: now.current.sessionId }),
          motions.current.ghosts,
          () => {
            if (motions.current.fold === fold) motions.current.fold = undefined;
          },
        );
      // The clicked line, and the other keys a joined run's line is open under.
      now.current.onToggleActivity(id, foldCovers(clicked));
    },
    [engine, motions, threadRef, endFlip, placedRows],
  );
  /// A disclosure's change, anchored on its row. A click on a fold toggle already holds its line and
  /// read the rows under it: the change plays in that.
  const runDisclosure = useCallback<RunDisclosure>(
    (anchorRow, apply) => {
      if (motions.current.clicked !== anchorRow) {
        engine.holdRow(anchorRow);
        captureFlip(anchorRow);
      }
      apply();
    },
    [engine, motions, captureFlip],
  );
  useEffect(() => {
    const node = scrollerRef.current;
    if (!node) return;
    const rowOf = (line: Element) => line.closest<HTMLElement>(".acpmux-row")?.dataset.rowId;
    const clickedIn = (id: string, toggle: HTMLElement) => {
      motions.current.clicked = id;
      motions.current.clickedToggle = toggle;
      setTimeout(() => {
        if (motions.current.clicked !== id) return;
        motions.current.clicked = undefined;
        motions.current.clickedToggle = undefined;
      });
    };
    /// Holds `line` of row `id` as `anchor` says (foldAnchor.ts): where the reader pressed it, if an
    /// update moved it since; until the control's change is drawn, however long the render takes;
    /// then for its fold. A line React draws anew is found again by its id.
    const hold = (id: string, line: HTMLElement, anchor: FoldAnchor) => {
      motions.current.held = anchor;
      const find = anchor.find;
      engine.holdRow(
        id,
        line,
        Math.abs(line.getBoundingClientRect().top - anchor.top) >= 0.5 ? anchor.top : undefined,
        {
          ms: anchor.span,
          // The row is read and placed by the pass that asks, so nothing of it is still unplaced.
          drawn: () => {
            notePlacement(anchor, false);
            return anchor.pending !== true;
          },
          ...(find && { find: () => node.querySelector<HTMLElement>(find) }),
        },
      );
    };
    // Where the pointer pressed a toggle: a drag or a selection that ends on it opens nothing, and holds
    // nothing. The press notes the line's place and holds nothing itself: if an update moves the line
    // before the click lands, the click's hold puts it back there.
    let pressedAt: { x: number; y: number } | undefined;
    let pressed: FoldAnchor | undefined;
    const notePressed = (event: PointerEvent) => {
      const toggle = event.button === 0 ? foldToggleAt(event.target, node) : undefined;
      pressedAt = toggle ? { x: event.clientX, y: event.clientY } : undefined;
      pressed = toggle ? holdFold(foldHoldTarget(toggle, node), undefined, toggle) : undefined;
    };
    const dropPressed = () => {
      pressed = undefined;
    };
    // A click on a disclosure line holds it in place before the row's own handler opens it.
    const holdClicked = (event: MouseEvent) => {
      const toggle = foldToggleAt(event.target, node);
      if (!toggle) return;
      const at = pressedAt;
      pressedAt = undefined;
      // A keyboard click (detail 0) had no press: an older, abandoned one is not its place.
      const from = event.detail > 0 ? pressed : undefined;
      pressed = undefined;
      if (!deliberateClick(event, toggle, at)) return;
      const line = foldHoldTarget(toggle, node);
      const id = rowOf(line);
      if (id === undefined) return;
      hold(id, line, clickFold(line, from, undefined, toggle));
      captureFlip(id);
      clickedIn(id, toggle);
    };
    // A collapsible's header asks to be held: a keyboard toggle, a header that is no disclosure
    // button, or the node a block chose to keep (its top to open, its control to close).
    const holdAsked = (event: Event) => {
      const header = event.target as HTMLElement | null;
      if (typeof header?.closest !== "function" || !node.contains(header)) return;
      const id = rowOf(header);
      if (id === undefined) return;
      event.preventDefault();
      // A line the reader opened that a new call's regroup moved in its row goes back where it was
      // drawn. A view that follows the latest row stays on it, and a click's hold already keeps its line.
      const regroup = (event as CustomEvent<unknown>).detail;
      if (isRegroupHold(regroup)) {
        if (!engine.following && !engine.holding) engine.holdRow(id, header, regroup.top);
        return;
      }
      // The click that asked already holds this row where it was pressed: the header keeps that place
      // and that click's control, whose state from before the click says when the change is drawn.
      const sameClick = motions.current.clicked === id && motions.current.clickedToggle !== undefined;
      hold(
        id,
        header,
        clickFold(header, motions.current.held, undefined, sameClick ? motions.current.clickedToggle : header),
      );
      if (motions.current.clicked !== id) captureFlip(id);
    };
    node.addEventListener("click", holdClicked, { capture: true });
    node.addEventListener("pointerdown", notePressed, { capture: true });
    node.addEventListener("pointercancel", dropPressed, { capture: true });
    node.addEventListener(ANCHORED_COLLAPSE_EVENT, holdAsked);
    return () => {
      node.removeEventListener("click", holdClicked, { capture: true });
      node.removeEventListener("pointerdown", notePressed, { capture: true });
      node.removeEventListener("pointercancel", dropPressed, { capture: true });
      node.removeEventListener(ANCHORED_COLLAPSE_EVENT, holdAsked);
      motions.current.held = undefined;
    };
  }, [engine, motions, scrollerRef, captureFlip]);

  // ---- A turn's end -----------------------------------------------------------------------------

  /// Before a commit replaces them, the rows drawn at a turn's end are read: the fold plays from them.
  /// Only within one chat: another chat in their place is a switch, never a fold. A turn that ended
  /// while the page was away, or whose running rows were a copy, draws ended in place.
  const beforeCommit = useCallback(
    (before: TurnRows, next: TurnRows) => {
      const copyBefore = motions.current.copy;
      if (next.rows !== before.rows) motions.current.copy = next.rowsAreCopy;
      if (before.sessionId !== next.sessionId) {
        motions.current.capture = undefined;
        return;
      }
      // A "Worked for" held open while the reader was scrolled up closes in the same motion.
      const closingHeld = now.current.heldWorkedClosing?.current === true && next.rows !== before.rows;
      const turnEnds = !copyBefore && endsTurn(before.rows, next.rows);
      if ((turnEnds || closingHeld) && !pageAway())
        motions.current.capture = captureTurnEnd(
          threadRef.current,
          scrollerRef.current,
          next.rows,
          next.sessionId,
          !turnEnds,
        );
    },
    [motions, scrollerRef, threadRef],
  );
  // The turn that just ended folds from the rows drawn then to the rows the engine placed in this commit.
  useLayoutEffect(() => {
    const capture = motions.current.capture;
    if (!capture) return;
    motions.current.capture = undefined;
    const host = threadRef.current;
    if (!host) return;
    settleTurnEnd(host, motions.current.end);
    motions.current.end = playTurnEnd(host, capture, sessionId, scrollerRef.current);
  }, [motions, rows, sessionId, scrollerRef, threadRef]);
  // Another chat shown, or the list unmounting: a playing fold ends at once.
  useLayoutEffect(
    () => () => {
      settleTurnEnd(threadRef.current, motions.current.end);
      motions.current.end = undefined;
    },
    [motions, threadRef, sessionId],
  );
  // After each commit: a fold copy no playing fold owns goes, and a reader's fold that is over (or
  // another chat's) leaves nothing drawn over the new rows. O(1) while the thread holds no copy.
  useLayoutEffect(() => {
    const end = motions.current.end;
    const active = motions.current.fold !== undefined && motions.current.fold.until > 0;
    const taken = sweepFoldCopies(
      threadRef.current,
      (copy) => (end?.done !== true && end?.copies.has(copy) === true) || (active && motions.current.ghosts.has(copy)),
    );
    if (!active && motions.current.ghosts.size > 0) {
      for (const ghost of motions.current.ghosts) ghost.remove();
      motions.current.ghosts.clear();
    }
    if (taken > 0) noteFoldCopyOrphan(taken, end === undefined ? "none" : end.done ? "settled" : "running");
    const fold = motions.current.fold;
    if (!fold || (performance.now() <= fold.until && fold.sessionId === sessionId)) return;
    settleTurnFold(threadRef.current, fold, motions.current.ghosts);
    motions.current.fold = undefined;
  });
  // Unmounted or hidden: the playing folds stop and release their rows and copies.
  useEffect(() => {
    const host = threadRef.current;
    const doc = host?.ownerDocument ?? document;
    const settle = () => {
      settleTurnFold(threadRef.current ?? host, motions.current.fold, motions.current.ghosts);
      motions.current.fold = undefined;
      for (const ghost of motions.current.ghosts) ghost.remove();
      motions.current.ghosts.clear();
    };
    const stopVisibility = subscribePageVisibilityWake(() => isPageHidden(doc) && settle(), doc);
    return () => {
      stopVisibility();
      settle();
      endFlip();
    };
  }, [motions, threadRef, endFlip]);

  const foldOpening = useCallback(() => motions.current.fold?.opening === true, [motions]);
  const [beforeCommitHolder] = useState(createBeforeCommitHolder);
  useInsertionEffect(() => {
    beforeCommitHolder.publish(beforeCommit);
  }, [beforeCommitHolder, beforeCommit]);
  const watch = createElement(BeforeCommit<TurnRows>, {
    view: { rows, sessionId, rowsAreCopy },
    read: beforeCommitHolder.read,
  });
  return { toggleRow, runDisclosure, foldOpening, watch };
}

function createBeforeCommitHolder() {
  let latest: ((before: TurnRows, next: TurnRows) => void) | undefined;
  return {
    publish(fn: (before: TurnRows, next: TurnRows) => void) {
      latest = fn;
    },
    read: (before: TurnRows, next: TurnRows) => latest?.(before, next),
  };
}

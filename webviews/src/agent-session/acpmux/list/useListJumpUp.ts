// "New since you looked" and Jump up on the anchored list, with the shipped list's rules
// (VirtualTranscript.tsx, conversation/SinceDivider.tsx, jumpUp.ts, transcript/jumpWiring.ts).
//
// The unread line is a row: its divider and banner follow their own store (conversation/unreadState.ts),
// and the list tells that store what is under the line and when the reader went back to the latest row.
// Jump up goes to where the reader left off: the unread line, else the mark their idle stretch pinned.
// The engine says where the view is (`watch`, `showsPoint`, `place`) and makes each move (`scrollToRow`
// on a glide).

import { useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { type HeldSpan, SinceTurnHold, sinceCount, sinceNews } from "../conversation/sinceNews";
import {
  noteUnreadCount,
  noteUnreadNews,
  readUnread,
  sinceDone,
  subscribeUnread,
  unreadPending,
} from "../conversation/unreadState";
import { IdleTracker, type PromptScan, jumpUpShown, jumpUpTarget, lastOwnPrompt } from "../jumpUp";
import { jumpUpButton } from "../jumpUp.experiment";
import { type AcpmuxRow, type PlacedLayout, SINCE_DIVIDER } from "../model";
import { indexOfRow } from "../transcript/rowIndex";
import { restingAnchor } from "../transcript/scrollAnchors";
import { useCommittedEvent } from "../useCommittedEvent";
import { useHeldPer } from "../useHeldPer";
import type { ListEngine, ListPlace } from "./listEngine";
import { jumpGlide } from "./listGlide";

const NO_HELD: readonly HeldSpan[] = [];
const NO_SUBSCRIPTION = () => () => {};
const NO_UNREAD = () => undefined;

/// "New since you looked" in these rows: the line's row and index for the shell's banner. Tells the
/// unread store whether anything new is under the line and how much, and that the banner has done its
/// job once the reader goes back to the latest row.
export function useListSince(view: {
  rows: readonly AcpmuxRow[];
  sessionId: string | undefined;
  sinceKey: string | undefined;
  working: boolean;
  following: boolean;
}): { sinceRow: AcpmuxRow | undefined; sinceIndex: number } {
  const { rows, sessionId, sinceKey, working, following } = view;
  const [hint] = useState(() => ({ current: -1 }));
  /// The turns the unread line holds back (sinceNews.ts `SinceTurnHold`).
  const [hold] = useState(() => new SinceTurnHold());
  const sinceIndex = sinceKey !== undefined ? indexOfRow(rows, SINCE_DIVIDER, hint) : -1;
  const sinceRow = sinceIndex >= 0 ? rows[sinceIndex] : undefined;
  // A running turn's rows are not news, nor a turn that ended with the reader at its bottom.
  const held = sinceRow !== undefined ? hold.spans(rows, sinceIndex, sinceKey, working, following) : NO_HELD;
  const hasNews = sinceRow !== undefined && sinceNews(rows, sinceIndex, held);
  // "157 new messages": counted only when the rows change, never per scroll frame. The spans are new
  // each render; the ones kept per key are what the count reads.
  let heldKey = "";
  for (let i = 0; i < held.length; i += 1) {
    const span = held[i]!;
    if (i > 0) heldKey += ",";
    heldKey += `${span.from}-${span.to}${span.seen ? "s" : ""}`;
  }
  const spans = useHeldPer(heldKey, () => held);
  const messages = useMemo(
    () => (hasNews ? sinceCount(rows, sinceIndex, undefined, spans) : undefined),
    [rows, sinceIndex, hasNews, spans],
  );
  useLayoutEffect(() => {
    if (sinceKey === undefined || sinceRow === undefined) return;
    noteUnreadNews(sinceKey, hasNews);
    noteUnreadCount(sinceKey, messages);
  }, [sinceKey, sinceRow, hasNews, messages]);
  // The reader's move back to following (a scroll, End, Jump to latest, a send) leaves the banner
  // nothing to offer, and a line seen on the way is read. A chat that opens follows from the start:
  // that is no move of the reader's, so its banner still shows.
  const followed = useRef({ sessionId, following });
  useLayoutEffect(() => {
    const before = followed.current;
    followed.current = { sessionId, following };
    if (following && !before.following && before.sessionId === sessionId && sinceKey !== undefined)
      sinceDone(sinceKey, true);
  }, [sessionId, following, sinceKey]);
  return { sinceRow, sinceIndex };
}

/// The stretch read against the layout (`IdleTracker.settle`). `read` counts the changes made to the
/// tracker outside a render: a compiled render reads the stretch again when it moves, not only when
/// the layout does.
const settled = (idle: IdleTracker, _read: number, layout: Parameters<IdleTracker["settle"]>[0]) => idle.settle(layout);

/// Jump up on the anchored list (jumpUp.ts): the control's state for the shell, and its press.
/// `latestShown`: Jump to latest shows, so Jump up waits. `toLatest`: Jump to latest's own move, for
/// a way back that leads to the latest row. `left`: a jump takes the view from what held it (Find).
export function useListJumpUp(
  engine: Pick<ListEngine, "following" | "place" | "placeUnder" | "showsPoint" | "watch" | "scrollToRow">,
  scroller: React.RefObject<HTMLElement | null>,
  view: {
    rows: readonly AcpmuxRow[];
    layout: PlacedLayout;
    viewHeight: number;
    sessionId: string | undefined;
    jumpButton: boolean;
    promptAuthor: string | undefined;
    sinceKey: string | undefined;
    sinceRow: AcpmuxRow | undefined;
    latestShown: boolean;
    sends: number;
    toLatest: () => void;
    left: () => void;
  },
): { jumpUp: boolean; upShown: boolean; jumpBackHeld: boolean; pressUp: () => void } {
  const { rows, layout, viewHeight, sessionId, jumpButton, promptAuthor, sinceKey, sinceRow, latestShown, sends } =
    view;
  /// Jump up's arm (jumpUp.experiment.ts), read once: `off` (default) draws no Jump up.
  const [on] = useState(() => experimentArm(jumpUpButton) === "on");
  /// The reader's idle stretch and its pinned mark, per chat, kept across reloads.
  const [idle] = useState(() => new IdleTracker());
  // This chat's stretch (the last chat's is kept first, so coming straight back reads it).
  idle.open(sessionId, jumpButton);
  /// The view when Jump up was pressed (null: at the latest row): a second press or Esc returns there.
  const back = useRef<{ place: ListPlace | null } | undefined>(undefined);
  const [jumpBackHeld, setJumpBackHeld] = useState(false);
  const dropBack = () => {
    if (!back.current) return;
    back.current = undefined;
    setJumpBackHeld(false);
  };
  const [promptScan] = useState<{ current: PromptScan }>(() => ({ current: { length: 0 } }));
  const [upHint] = useState(() => ({ current: -1 }));
  /// An act of the reader's let go of the mark with no render of the list: one render reads it. The
  /// count is what that render's read of the stretch depends on (the tracker is no React state).
  const [idleRead, readIdle] = useState(0);
  const unreadView = useSyncExternalStore(
    on ? subscribeUnread : NO_SUBSCRIPTION,
    on ? readUnread : NO_UNREAD,
    on ? readUnread : NO_UNREAD,
  );
  const jumpUp = jumpButton && on;
  const ownPrompt = jumpUp ? lastOwnPrompt(rows, promptScan, promptAuthor) : undefined;
  // The stretch's place row is read each render: its hint keeps the lookup O(1) while rows append.
  const idleNow = settled(idle, idleRead, {
    topOf: (place) => {
      const index = indexOfRow(rows, place.rowId, idle.hint);
      return index >= 0 ? layout.geometry.topAt(index) + place.offset : undefined;
    },
    rows,
    heightAt: (index) => layout.geometry.heightAt(index),
    indexOf: (place) => indexOfRow(rows, place.rowId, idle.hint),
    totalHeight: layout.totalHeight,
    viewHeight,
    lastPrompt: ownPrompt?.id,
  });
  // Where Jump up goes: the unread line while unread, else the pinned mark.
  const target = jumpUp
    ? jumpUpTarget(sinceRow && unreadPending(sinceKey, unreadView) ? SINCE_DIVIDER : undefined, idleNow.mark)
    : undefined;
  const targetIndex = target ? indexOfRow(rows, target.rowId, upHint) : -1;
  // The stretch's place and mark are kept for the chat's next load: on change once a hand scroll
  // settles (IdleTracker.keepSoon), and at once when the pane goes.
  useEffect(() => idle.keepSoon());
  useEffect(() => () => idle.keepNow(), [idle]);

  /// The target is out of sight: above the view's top, or under the bottom stack. The view moves with
  /// no render of the list, so the engine's watcher keeps this.
  const [off, setOff] = useState(false);
  const offNow = useRef(off);
  /// Whether the view followed at the last pass, and in which chat: another chat opens following.
  const follows = useRef({ sessionId, following: true });
  /// Jump up's own way back to the latest row is under way: not an act that lets go of the mark.
  const returning = useRef(false);
  const viewed = useCommittedEvent((byHand: boolean) => {
    const marked = idle.state.mark !== undefined;
    const following = engine.following;
    if (byHand) {
      // The reader's own scroll: an idle stretch starts where it rests, a third down the view where a
      // press puts it back, the pinned mark goes, and a way back Jump up held is let go.
      idle.scrolled(engine.placeUnder(viewHeight / 3));
      dropBack();
    } else if (
      following &&
      !follows.current.following &&
      follows.current.sessionId === sessionId &&
      !returning.current &&
      !idle.state.sent
    ) {
      // Jump to latest or a go-to-end key is the reader's act too: the mark goes and a stretch starts
      // at the latest row, so Jump up never comes up just because they pressed it.
      const end = Math.max(0, layout.totalHeight - viewHeight);
      idle.scrolled(restingAnchor(end + viewHeight / 3, false, layout, rows) ?? undefined);
      dropBack();
    }
    follows.current = { sessionId, following };
    if (marked && idle.state.mark === undefined) readIdle((count) => count + 1);
    const shows = target && targetIndex >= 0 ? engine.showsPoint(target.rowId, target.offset, targetIndex) : undefined;
    // Asked only when the answer moves: this runs on every pass.
    if (offNow.current === (shows === false)) return;
    offNow.current = shows === false;
    setOff(offNow.current);
  });
  useLayoutEffect(() => engine.watch(viewed), [engine, viewed]);
  // A render can change the target with no pass of the engine's (the unread line read, a mark pinned).
  useLayoutEffect(() => viewed(false), [viewed, target?.rowId, target?.offset, targetIndex]);

  // The reader sent a prompt: the pinned mark goes, an idle stretch starts at the prompt's row once it
  // comes, and a way back goes with the move to the latest row.
  const seenSends = useRef(sends);
  const sent = useCommittedEvent(() => {
    if (sends === seenSends.current) return;
    seenSends.current = sends;
    if (!jumpButton) return;
    dropBack();
    const marked = idle.state.mark !== undefined;
    idle.sent(promptScan.current.found);
    if (marked) readIdle((count) => count + 1);
  });
  useLayoutEffect(() => sent(), [sent, sends]);

  /// A press goes back along the way a press holds, else to where the reader left off, holding where
  /// the view is. The reader asked for that place, so the view stops following. It glides on Jump to
  /// latest's ride (list/listGlide.ts), and cuts with Reduce Motion or cmux's animations off.
  const pressUp = useCommittedEvent(() => {
    const held = back.current;
    if (held) {
      dropBack();
      view.left();
      if (held.place === null) {
        returning.current = true;
        view.toLatest();
        returning.current = false;
      } else engine.scrollToRow(held.place.rowId, 0, held.place.offset, jumpGlide(scroller.current));
      return;
    }
    const place = engine.place();
    if (!target || targetIndex < 0 || place === undefined) return;
    back.current = { place };
    setJumpBackHeld(true);
    view.left();
    // The place pressed for, a third down the view. Held by its row: the target can change under the
    // glide (the New line read as it comes into view), and the view must not turn round to it.
    engine.scrollToRow(target.rowId, viewHeight / 3, target.offset, jumpGlide(scroller.current));
  });
  // Esc goes back while Jump up holds a way back, unless an earlier handler (the composer's
  // Stop-arming Esc, a menu, a picker) took the key.
  useEffect(() => {
    if (!jumpBackHeld) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      pressUp();
    };
    let bound = false;
    const syncVisibility = () => {
      if (isPageHidden(document)) {
        if (bound) {
          window.removeEventListener("keydown", onKey);
          bound = false;
        }
        return;
      }
      if (!bound) {
        window.addEventListener("keydown", onKey);
        bound = true;
      }
    };
    syncVisibility();
    const stopVisibility = onPageVisibilityChange(syncVisibility, document);
    return () => {
      stopVisibility();
      if (bound) window.removeEventListener("keydown", onKey);
    };
  }, [jumpBackHeld, pressUp]);
  // Another chat: its own places (its idle stretch loads with it); nothing held from this one.
  const leftChat = useCommittedEvent(dropBack);
  useLayoutEffect(() => leftChat(), [leftChat, sessionId]);

  // One control at a time: while Jump to latest shows, Jump up waits. A held way back is still Esc's.
  return { jumpUp, upShown: jumpUp && !latestShown && jumpUpShown(off, jumpBackHeld), jumpBackHeld, pressUp };
}

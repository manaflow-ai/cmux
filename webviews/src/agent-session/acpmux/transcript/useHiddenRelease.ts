// HIDDEN RELEASE: a hidden page's chat (another chat tab or workspace shows) releases its mounted
// rows and keeps the rows, drawn heights, layout and scroller offset over a spacer holding the
// layout's height. A hidden chat held ~71 rows of hooks, effects, fibers and memo caches (~4.1 MB
// JS heap) and 3.7 MB of DOM/style in the shared renderer, so each grew every major collection
// (bench/sim-ladder.bench.ts chats; cmuxterm-hq goals/sim-fidelity-flat-ladder.md). Shown again,
// rows mount at the same offset in the `visibilitychange` inside `flushSync`, so placement and
// measures run before the first frame.
// Only a page the engine stopped drawing releases: one the host keeps drawn out of sight
// (AgentPageDrawnParking.swift) reads "hidden" too, and releasing there showed an empty transcript
// under the composer on switch back (https://github.com/manaflow-ai/cmux/issues/66573).
// Release waits `HIDDEN_RELEASE_DELAY_MS` (20 s): quick tab switches stay live and instant,
// hide/hibernation snapshots never race a 0 ms unmount, and idle background tabs still reclaim RAM.
// A focused row or selected transcript text keeps rows mounted to avoid losing them.
//
// One rule for both lists: VirtualTranscript's TranscriptView and the anchored list (list/AnchoredList.tsx).

import { type RefObject, useEffect, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { pageDrawn } from "../../../pages/shared/drawnAway";
import { TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE } from "../chatSnapshot/shared";

/**
 * Grace window before a hidden, not-drawn transcript releases its mounted DOM rows.
 * Short tab bounces stay warm and instant while genuinely idle background tabs still reclaim RAM.
 */
export const HIDDEN_RELEASE_DELAY_MS = 20_000;

type HiddenReleaseWindow = Window & { __cmuxHiddenReleaseDelayMs?: number };

function hiddenReleaseDelayMs(doc: Document): number {
  const override = (doc.defaultView as HiddenReleaseWindow | null)?.__cmuxHiddenReleaseDelayMs;
  return typeof override === "number" && override >= 0 ? override : HIDDEN_RELEASE_DELAY_MS;
}

/**
 * Whether the transcript in the scroller `ref` has released its rows: a render that reads true mounts none.
 * `onShow` runs in the `flushSync` that takes the rows back, for state the same render reads.
 */
export function useHiddenRelease(ref: RefObject<HTMLElement | null>, onShow?: () => void, sessionId?: string): boolean {
  const [rowsReleased, setRowsReleased] = useState(false);
  const rowsReleasedRef = useRef(false);
  const hideTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const prevSessionRef = useRef(sessionId);
  const shown = useRef(onShow);
  useLayoutEffect(() => {
    shown.current = onShow;
  });
  // A prewarmed spare adopted into a real chat (or switched while drawn) must never stay stuck with
  // its rows released or let a queued hide timer release rows right after adoption.
  useLayoutEffect(() => {
    const prev = prevSessionRef.current;
    prevSessionRef.current = sessionId;
    const adopted = prev === undefined && sessionId !== undefined;
    const doc = ref.current?.ownerDocument ?? document;
    if (adopted || pageDrawn(doc)) {
      clearTimeout(hideTimerRef.current);
      hideTimerRef.current = undefined;
    }
    if (!rowsReleasedRef.current) return;
    if (pageDrawn(doc) || adopted) {
      rowsReleasedRef.current = false;
      setRowsReleased(false);
      shown.current?.();
    }
  }, [ref, sessionId]);
  useEffect(() => {
    const node = ref.current;
    const doc = node?.ownerDocument ?? document;
    const cancelHide = () => {
      clearTimeout(hideTimerRef.current);
      hideTimerRef.current = undefined;
    };
    const set = (released: boolean) => {
      rowsReleasedRef.current = released;
      flushSync(() => {
        setRowsReleased(released);
        if (!released) shown.current?.();
      });
    };
    const changed = () => {
      cancelHide();
      // Hidden to the reader but still drawn (chat tab parked drawn, ../../pages/shared/drawnAway.ts):
      // rows stay, since the pane shows the last drawing the moment the tab returns.
      if (pageDrawn(doc)) {
        if (rowsReleasedRef.current) set(false);
        return;
      }
      hideTimerRef.current = setTimeout(() => {
        hideTimerRef.current = undefined;
        const scroller = ref.current;
        if (pageDrawn(doc) || !scroller || rowsReleasedRef.current) return;
        const active = doc.activeElement;
        if (active && active !== scroller && scroller.contains(active)) return;
        const selection = doc.getSelection();
        if (selection && !selection.isCollapsed && selection.anchorNode && scroller.contains(selection.anchorNode))
          return;
        set(true);
      }, hiddenReleaseDelayMs(doc));
    };
    const restoreIfDrawn = () => {
      if (!pageDrawn(doc)) return;
      cancelHide();
      if (rowsReleasedRef.current) set(false);
    };
    const restoreOnAdopt = () => {
      cancelHide();
      if (rowsReleasedRef.current) set(false);
    };
    doc.addEventListener("visibilitychange", changed);
    const view = doc.defaultView;
    view?.addEventListener("pageshow", restoreIfDrawn);
    view?.addEventListener("focus", restoreIfDrawn);
    view?.addEventListener("acpmux-session-adopt", restoreOnAdopt);
    return () => {
      cancelHide();
      doc.removeEventListener("visibilitychange", changed);
      view?.removeEventListener("pageshow", restoreIfDrawn);
      view?.removeEventListener("focus", restoreIfDrawn);
      view?.removeEventListener("acpmux-session-adopt", restoreOnAdopt);
    };
  }, [ref]);
  // The released state is also on the scroller for the chat copy's writer (chatSnapshot/live.ts): a
  // transcript with rows released is not what the chat shows, so the copy written on hide stays.
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    if (rowsReleased) node.setAttribute(TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE, "");
    else node.removeAttribute(TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE);
  }, [ref, rowsReleased]);
  return rowsReleased;
}

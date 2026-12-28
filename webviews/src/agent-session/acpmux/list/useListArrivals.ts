// The anchored list's arrivals on a page: `ListArrivals` (listArrivals.ts) fed each render's rows, the
// chat's open (conversation/openBreakpoint.ts), the page going away, and the fade a chat read cold
// opens with. Returns what `drawRowFrames` takes for them.

import { startTransition, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { type ChatOpen, type ChatRows, drawnKey, openChat } from "../conversation/openBreakpoint";
import { holdUntilSettled, unsettledHeights } from "../conversation/unsettledHeights";
import type { AcpmuxRow } from "../model";
import { HOLD_SETTLE_MS } from "../summary/heldWhileScrolling";
import { fadeInOpenedChat } from "../transcript/openFade";
import { useChatSwitch } from "./useChatSwitch";
import { ListArrivals, OLDER_LATE_VIEWPORTS } from "./listArrivals";

const NO_ROWS: readonly AcpmuxRow[] = [];

/// The engine as this file reads it.
type ArrivalView = {
  movedWithin(ms: number): boolean;
  nearFirstRow(viewports: number): boolean;
};

export type ListArrivalProps = {
  rows: readonly AcpmuxRow[];
  sessionId: string | undefined;
  loading: boolean;
  sends: number;
  coldOpen: number | undefined;
  onColdOpenShown: ((open: number) => void) | undefined;
  clockOffset: number;
  /// A "Worked for" the reader opened reveals rows now (useListFolds.ts).
  foldOpening: () => boolean;
  /// When provided by the transcript, true only when a sessionless new chat took its assigned id
  /// (`didTakeSession`), preventing empty/New-Tab switches from sharing `frameKey === ""` across chats.
  tookSession?: boolean;
};

/**
 * Decides, in the render that brings them, which rows enter or fade in. Call it before `drawRowFrames`.
 *
 * `switched`: another chat than the last committed one is drawn, a load. `frameKey`: the session a
 * row frame's key names, which a new chat keeps when it takes the session its first prompt started,
 * so that prompt's row and its thinking line stay mounted and finish their entrance.
 */
export function useListArrivals(
  engine: ArrivalView,
  scroller: React.RefObject<HTMLElement | null>,
  props: ListArrivalProps,
) {
  const { rows, sessionId, loading, sends, coldOpen, onColdOpenShown, clockOffset, foldOpening } = props;
  const sessionKey = sessionId ?? "";
  const [arrivals] = useState(() => new ListArrivals(() => scroller.current));
  // The chat last committed, kept in state: the render that draws another one already draws it as a
  // load, and the reset below runs after that frame.
  const [shownSession, setShownSession] = useState(sessionKey);
  const switched = shownSession !== sessionKey;
  const tookSession = props.tookSession ?? (switched && shownSession === "");
  const [frameSession, setFrameSession] = useState({ session: sessionKey, key: sessionKey });
  const frameKey =
    frameSession.session === sessionKey || (tookSession && frameSession.session === "") ? frameSession.key : sessionKey;
  if (frameSession.session !== sessionKey) setFrameSession({ session: sessionKey, key: frameKey });
  useEffect(() => {
    if (!switched) return;
    startTransition(() => setShownSession(sessionKey));
    // Pending entrances are the last chat's, except a new chat's first prompt across its session.
    if (!tookSession) arrivals.entering.clear();
  }, [arrivals, switched, sessionKey, tookSession]);
  // A page that hides drops its pending entrances: WebKit would play them on return.
  useEffect(
    () =>
      subscribePageVisibilityWake(() => {
        if (isPageHidden(document)) arrivals.entering.clear();
      }),
    [arrivals],
  );
  useEffect(() => () => arrivals.older.disconnect(), [arrivals]);

  // The tick the reader opened this chat: what it held before is history and never enters.
  const opened = useMemo(() => openChat(sessionKey), [sessionKey]);
  arrivals.take({
    rows,
    switched,
    opened,
    loading,
    sends,
    coldOpen,
    clockOffset,
    moving: () => engine.movedWithin(HOLD_SETTLE_MS),
    atLoadedTop: () => engine.nearFirstRow(OLDER_LATE_VIEWPORTS),
    foldOpening,
  });
  // Rows a commit drew are the page's (`ChatDrawn`), from the first that differs from the last commit's
  // on: a render React drops leaves no trace.
  const committed = useRef<{ drawn: ChatRows; rows: readonly AcpmuxRow[] } | undefined>(undefined);
  const drawn = opened.drawn;
  useLayoutEffect(() => {
    const last = committed.current?.drawn === drawn ? committed.current.rows : NO_ROWS;
    let from = 0;
    while (from < rows.length && from < last.length && rows[from] === last[from]) from += 1;
    for (let index = from; index < rows.length; index += 1) drawn.add(drawnKey(rows[index]!));
    committed.current = { drawn, rows };
  }, [rows, drawn]);

  useColdOpenFade(scroller, { sessionId, coldOpen, shown: rows.length > 0, opened, onColdOpenShown });

  const onEntered = useCallback((key: string) => arrivals.entering.delete(key), [arrivals]);
  const onLoadFaded = useCallback((id: string) => arrivals.loadFade.shown(id), [arrivals]);
  const onOlderShown = useCallback((id: string) => arrivals.older.shown(id), [arrivals]);
  return {
    sources: arrivals.sources,
    rowsChange: arrivals.rowsChange,
    frameKey,
    // Another chat's rows are a load, not live arrivals: the reset runs after this render.
    enters: !switched || tookSession,
    loadFades: !switched,
    switched,
    onEntered,
    onLoadFaded,
    onOlderShown,
  };
}

/// A chat read cold fades in once, on the first frame that draws its rows, before paint
/// (`VirtualTranscriptProps.coldOpen`). One whose parts are still settling (math, diagrams, images)
/// is held unseen until they have their height, then fades in where it is.
function useColdOpenFade(
  scroller: React.RefObject<HTMLElement | null>,
  view: {
    sessionId: string | undefined;
    coldOpen: number | undefined;
    shown: boolean;
    opened: ChatOpen;
    onColdOpenShown: ((open: number) => void) | undefined;
  },
) {
  const { sessionId, coldOpen, shown, opened, onColdOpenShown } = view;
  const bySwitch = useChatSwitch(scroller, { sessionId, hasRows: shown, coldOpen });
  const fadedOpen = useRef<number | undefined>(undefined);
  /// The open whose cold fade played: a later cold open of it does not.
  const fadedSession = useRef<ChatOpen | undefined>(undefined);
  /// The fade and the hold running on this transcript: each ends with its chat.
  const openFade = useRef<Animation | undefined>(undefined);
  const openHold = useRef<(() => void) | undefined>(undefined);
  useLayoutEffect(
    () => () => {
      openFade.current?.cancel();
      openFade.current = undefined;
      openHold.current?.();
      openHold.current = undefined;
    },
    [sessionId],
  );
  useLayoutEffect(() => {
    if (coldOpen === undefined || !shown || fadedOpen.current === coldOpen) return;
    fadedOpen.current = coldOpen;
    openFade.current?.cancel();
    openHold.current?.();
    // A chat drawn or faded in since it opened shows at once: a reload over it is no first load.
    const shownBefore = opened.drewBefore || fadedSession.current === opened;
    fadedSession.current = opened;
    const show = () => {
      openHold.current = undefined;
      openFade.current = shownBefore || bySwitch.current ? undefined : fadeInOpenedChat(scroller.current);
      onColdOpenShown?.(coldOpen);
    };
    // A switch under the chat switch motion is drawn by its own play: no fade, and no hold.
    // On revisited chats or kept-tail opens, still hold briefly if unmeasured parts (diagrams,
    // math, unsized images) are settling so they never pop in and jump after reveal.
    if (bySwitch.current || (shownBefore && unsettledHeights() === 0)) show();
    else openHold.current = holdUntilSettled(scroller.current, show);
  }, [scroller, coldOpen, shown, onColdOpenShown, opened, bySwitch]);
}

// The anchored list's open hold: a short chat cut by its first page waits out of sight for the read
// that says whether it is whole (transcript/openHold.ts has the rule, shared with the shipped list).
//
// While it waits its rows are placed from the view's top and it asks for the page above them. The
// page that makes it whole shows it once, at the top; one that fills the view shows it at its end. A
// read slower than OPEN_HOLD_MS shows it at the view's foot, where a chat with turns to load rests.

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { fadeInOpenedChat } from "../transcript/openFade";
import {
  OPEN_HOLD_MS,
  type OpenHold,
  type OpenHoldInput,
  openHeld,
  openHoldNext,
  openHoldRanOut,
  openRestsAtTop,
} from "../transcript/openHold";

export type ListOpenHold = {
  /// The chat's rows wait out of sight.
  held: boolean;
  /// Whether a chat shorter than the view rests at the view's foot, with `unloaded` turns above it.
  restsAtFoot: (unloaded: number | undefined) => boolean;
  /// Decides the hold for this render's frame. Called in render: a change draws again before the commit.
  settle: (input: OpenHoldInput) => void;
};

export function useListOpenHold(
  scroller: React.RefObject<HTMLElement | null>,
  sessionId: string | undefined,
): ListOpenHold {
  const [state, set] = useState<OpenHold | undefined>();
  const held = openHeld(state, sessionId);
  useEffect(() => {
    if (!held || sessionId === undefined) return;
    const start = Date.now();
    const dueAt = start + OPEN_HOLD_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let active = true;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      active = false;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const expire = () => {
      timer = undefined;
      if (!active) return;
      stop();
      set((now) => (openHeld(now, sessionId) ? openHoldRanOut(sessionId) : now));
    };
    const arm = (at: number) => {
      if (!active || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        expire();
        return;
      }
      // timeout: a read slower than this shows the rows at the foot; hibernates while hidden and clears when the hold ends.
      timer = setTimeout(expire, left);
    };
    if (!isPageHidden()) arm(start);
    if (active) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (!active) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [held, sessionId]);
  // The chat that waited fades in where its rows are placed. The fade ends with its chat.
  const waited = useRef<string | undefined>(undefined);
  const fade = useRef<Animation | undefined>(undefined);
  useLayoutEffect(() => {
    const before = waited.current;
    waited.current = held ? sessionId : undefined;
    if (!held && before !== undefined && before === sessionId) fade.current = fadeInOpenedChat(scroller.current);
  }, [scroller, held, sessionId]);
  useLayoutEffect(
    () => () => {
      fade.current?.cancel();
      fade.current = undefined;
    },
    [sessionId],
  );
  return {
    held,
    // A chat seen whole and shorter than the view opens at the top again, also when its first page is cut.
    restsAtFoot: (unloaded) => unloaded !== 0 && !held && !openRestsAtTop(sessionId),
    settle: (input) => {
      const next = openHoldNext(state, input);
      if (next !== state) set(next);
    },
  };
}

import { useEffect, useMemo, useSyncExternalStore } from "react";
import { newMessagesLabel } from "../conversation/newMessagesLabel";
import { SINCE_DWELL_MS, useDissipate } from "../conversation/unreadDwell";
import { noteUnreadSide, readUnread, sinceDone, subscribeUnread, unreadShows } from "../conversation/unreadState";
import { useT } from "../i18n";
import { appFollowing, onMetalUnread, subscribeMetalRows } from "./asked";
import { useMetalOnly } from "./overTranscript";
import type { Unread } from "./unread";

/// The unread line for the app, whose reader is where the app says: once it was on screen a while to a reader at the pane, or
/// was seen and the chat's end reached, it goes, as the page's own does.
export function useUnread(): Unread | undefined {
  const t = useT();
  const view = useSyncExternalStore(subscribeUnread, readUnread, readUnread);
  const solo = useMetalOnly();
  const shown = view && unreadShows(view.mark, view) ? view : undefined;
  useDissipate(shown?.mark ?? "", solo && shown?.side === "in", SINCE_DWELL_MS);
  useEffect(
    () =>
      onMetalUnread((side) => {
        const now = readUnread();
        if (now) noteUnreadSide(now.mark, side);
      }),
    [],
  );
  useEffect(() => {
    let was = appFollowing();
    return subscribeMetalRows(() => {
      const now = appFollowing();
      const mark = readUnread()?.mark;
      if (now && was === false && mark !== undefined) sinceDone(mark, true);
      was = now;
    });
  }, []);
  const mark = shown?.mark;
  const placed = shown?.placed === true;
  const word = t("since.new");
  const label = shown?.count ? newMessagesLabel(t, shown.count) : word;
  const news = useMemo(() => ({ label, word }), [label, word]);
  return useMemo(() => (mark === undefined ? undefined : { mark, placed, news }), [mark, placed, news]);
}

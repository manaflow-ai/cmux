import { useEffect, useState } from "react";
import type { SettingsState } from "../store";
import { buildSidebarSearch, SidebarSearchResults } from "./SidebarSearchResults";

/** The rehearsed query: one letter that finds many settings, so most of the result code runs. */
const SAMPLE = "s";
/** How long the drawn rows stay: two frames, so their style and layout run. */
const HOLD_FRAMES = 2;
/** The longest they stay when no frame comes (a window hidden meanwhile). */
const HOLD_BOUND_MS = 250;
const ignore = () => {};

/**
 * One search, rehearsed unseen (agent-session spareRehearsal.tsx does the same for the chat): the
 * sample query is scored and its result rows are drawn offscreen, inert and hidden, for two frames,
 * then `onDone`. The session's first search key then runs code that already ran (searchRehearsal.test).
 * Its rows carry none of the results' roles or data attributes, so no lookup of the page finds them.
 */
export function SearchRehearsal({ state, onDone }: { state: SettingsState; onDone: () => void }) {
  // The page state of the moment it starts: a change meanwhile needs no second rehearsal.
  const [model] = useState(() => buildSidebarSearch(SAMPLE, state));
  useEffect(() => {
    const pending = { frame: 0 };
    const hold = (frames: number) => {
      pending.frame = requestAnimationFrame(() => (frames > 1 ? hold(frames - 1) : onDone()));
    };
    hold(HOLD_FRAMES);
    const bound = setTimeout(onDone, HOLD_BOUND_MS);
    return () => {
      cancelAnimationFrame(pending.frame);
      clearTimeout(bound);
    };
  }, [onDone]);
  return (
    <div className="sidebar-search-rehearsal" aria-hidden="true" inert data-search-rehearsal="">
      <SidebarSearchResults
        rehearsal
        query={SAMPLE}
        model={model}
        activeIndex={0}
        selectedId={null}
        onSelect={ignore}
        onHover={ignore}
      />
    </div>
  );
}

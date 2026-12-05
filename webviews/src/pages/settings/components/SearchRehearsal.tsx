import { useEffect, useState } from "react";
import { preparedSearchOptions } from "../preparedSearch";
import type { SettingsState } from "../store";
import { buildSidebarSearch, SidebarSearchResults } from "./SidebarSearchResults";

/** The rehearsed query: one letter that finds many settings, so most of the result code runs. */
const SAMPLE = "s";
/** How long the drawn rows stay: two frames, so their style and layout run. */
const HOLD_FRAMES = 2;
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
  useFrameHold(HOLD_FRAMES, onDone);
  // A sample that finds nothing draws only the empty state: nothing to warm.
  if (model.sections.length === 0) return null;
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

/** Calls `onDone` after `frames` frames, or after the options' bound when no frame comes. */
function useFrameHold(frames: number, onDone: () => void): void {
  useEffect(() => {
    const pending = { frame: 0 };
    const hold = (left: number) => {
      pending.frame = requestAnimationFrame(() => (left > 1 ? hold(left - 1) : onDone()));
    };
    hold(frames);
    const bound = setTimeout(onDone, preparedSearchOptions.holdBoundMs);
    return () => {
      cancelAnimationFrame(pending.frame);
      clearTimeout(bound);
    };
  }, [frames, onDone]);
}

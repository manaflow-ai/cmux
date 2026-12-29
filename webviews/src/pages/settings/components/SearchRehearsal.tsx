import { useEffect, useMemo, useState } from "react";
import { createPortal } from "react-dom";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { preparedSearchOptions } from "../preparedSearch";
import { useStore } from "../context";
import { SearchField } from "./SearchField";
import { buildSidebarSearch } from "./sidebarSearch";
import { SidebarSearchResults } from "./SidebarSearchResults";

/** The rehearsed letter: one that finds many settings, so most of the result code runs. */
const SAMPLE = "s";
/** How long the drawn rows stay: two frames, so their style and layout run. */
const HOLD_FRAMES = 2;
const ignore = () => {};

/**
 * One search, rehearsed unseen (agent-session spareRehearsal.tsx does the same for the chat): once the
 * page is shown, the sample letter is typed into a search field of the rehearsal's own, a key as a person's, through the
 * field's key and change handlers to an update of the page; the rows it asks for are drawn offscreen,
 * inert and hidden, for two frames, then `onDone`. The session's first search key then runs code that
 * already ran (searchRehearsal.test). The field sits off the page, in an element never attached:
 * no listener of the page or window hears its key, no lookup finds it and it never takes the focus.
 * The rows carry none of the results' roles or data attributes, so no lookup of the page finds them.
 */
export function SearchRehearsal({ onDone }: { onDone: () => void }) {
  const store = useStore();
  const [offPage] = useState(() => document.createElement("div"));
  const [query, setQuery] = useState("");
  // The page state of the moment it starts: a change meanwhile needs no second rehearsal.
  const [shown] = useState(store.getSnapshot);
  const model = useMemo(() => (query ? buildSidebarSearch(query, shown) : null), [query, shown]);
  useKeyOnceShown(offPage, SAMPLE);
  // Held from the key on: the page is shown, so frames come.
  useFrameHold(HOLD_FRAMES, query !== "", onDone);
  return (
    <>
      {createPortal(<SearchField query={query} onQuery={setQuery} onSubmit={ignore} />, offPage)}
      {/* A sample that finds nothing draws only the empty state: nothing to warm. */}
      {model && model.sections.length > 0 && (
        <div className="sidebar-search-rehearsal" aria-hidden="true" inert data-search-rehearsal="">
          <SidebarSearchResults
            rehearsal
            query={query}
            model={model}
            activeIndex={0}
            selectedId={null}
            onSelect={ignore}
            onHover={ignore}
          />
        </div>
      )}
    </>
  );
}

/** Types `key` into the field in `offPage` once the page is shown (`preparedSearchOptions.whenShown`). */
function useKeyOnceShown(offPage: HTMLElement, key: string): void {
  useEffect(
    () =>
      preparedSearchOptions.whenShown(() => {
        const input = offPage.querySelector("input");
        if (input) typeKey(input, key);
      }),
    [offPage, key],
  );
}

/** One key typed into `input` as the system types it: down, the edit, its change, up. */
function typeKey(input: HTMLInputElement, key: string): void {
  const view = input.ownerDocument.defaultView!;
  const pressed = { key, code: `Key${key.toUpperCase()}`, bubbles: true, cancelable: true };
  const edit = { inputType: "insertText", data: key, bubbles: true };
  input.dispatchEvent(new view.KeyboardEvent("keydown", pressed));
  input.dispatchEvent(new view.InputEvent("beforeinput", { ...edit, cancelable: true }));
  // The prototype's setter, past React's value tracker: the change reads as typed.
  Object.getOwnPropertyDescriptor(view.HTMLInputElement.prototype, "value")!.set!.call(input, input.value + key);
  input.dispatchEvent(new view.InputEvent("input", edit));
  input.dispatchEvent(new view.KeyboardEvent("keyup", pressed));
}

/** Once `active`, calls `onDone` after `frames` frames, or after the options' bound when no frame comes. */
function useFrameHold(frames: number, active: boolean, onDone: () => void): void {
  useEffect(() => {
    if (!active) return;
    const doc = typeof document === "undefined" ? undefined : document;
    let frame: number | undefined;
    let finished = false;
    let stopVisibility: (() => void) | undefined;
    const cancelFrame = () => {
      if (frame !== undefined) {
        cancelAnimationFrame(frame);
        frame = undefined;
      }
    };
    const finish = () => {
      if (finished) return;
      finished = true;
      cancelFrame();
      clearTimeout(bound);
      stopVisibility?.();
      stopVisibility = undefined;
      onDone();
    };
    const hold = (left: number) => {
      if (finished || isPageHidden(doc)) return;
      frame = requestAnimationFrame(() => {
        frame = undefined;
        if (finished || isPageHidden(doc)) return;
        if (left > 1) hold(left - 1);
        else finish();
      });
    };
    const bound = setTimeout(finish, preparedSearchOptions.holdBoundMs);
    if (doc && typeof doc.addEventListener === "function") {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) cancelFrame();
        else if (!finished && frame === undefined) hold(1);
      }, doc);
    }
    if (!isPageHidden(doc)) hold(frames);
    return () => {
      finished = true;
      cancelFrame();
      clearTimeout(bound);
      stopVisibility?.();
      stopVisibility = undefined;
    };
  }, [frames, active, onDone]);
}

import { useLayoutEffect, useRef } from "react";
import { Icon } from "../icons";
import { FindPill, type FindPillIconRole } from "../ui/FindPill";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import type { DiffViewerLabelResolver } from "../labels";
import type { DiffFindController } from "./useDiffFind";

type FindBarProps = {
  controller: DiffFindController;
  label: DiffViewerLabelResolver;
  query: string;
  /** Increments on every open/refocus request (Cmd+F, native forward). */
  requestToken: number;
};

/** The native pill's roles in the viewer's icon set. */
const ICONS = {
  search: "search",
  previous: "chevronUp",
  next: "chevronDown",
  close: "close",
} as const satisfies Record<FindPillIconRole, string>;

const FIND_BAR_IDS = { root: "diff-find-bar", field: "diff-find-input", count: "diff-find-count" } as const;

function renderFindIcon(role: FindPillIconRole) {
  return <Icon name={ICONS[role]} />;
}

/**
 * The diff viewer's find-in-page bar: the shared find pill (ui/FindPill.tsx). Rendered inside the `#viewer` scroll
 * container as a sticky overlay; mounting it installs the highlight painter
 * through `controller.findBarRef`.
 */
export function FindBar({ controller, label, query, requestToken }: FindBarProps) {
  const inputRef = useRef<HTMLInputElement | null>(null);
  const { matches, activeIndex, setQuery, goToNext, goToPrevious, closeFind, findBarRef } = controller;

  // Focus and select the query on every open/refocus request. Selecting lets
  // a recovered previous query be typed over immediately.
  useLayoutEffect(() => {
    if (requestToken <= 0) return;
    const input = inputRef.current;
    if (!input) return;
    const doc = input.ownerDocument;
    const focusAndSelect = () => {
      if (isPageHidden(doc)) return false;
      input.focus();
      input.select();
      return true;
    };
    if (focusAndSelect()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusAndSelect();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [requestToken]);

  const hasQuery = query !== "";
  const total = matches.length;
  const current = total === 0 ? 0 : activeIndex + 1;
  const status = !hasQuery
    ? ""
    : total === 0
      ? label("findNoMatches")
      : label("findCount").replace("{current}", String(current)).replace("{total}", String(total));

  return (
    <div id="diff-find-anchor" ref={(element) => findBarRef(element)}>
      <FindPill
        query={query}
        onQueryChange={setQuery}
        status={status}
        noMatches={hasQuery && total === 0}
        canStep={total > 0}
        onNext={goToNext}
        onPrevious={goToPrevious}
        onClose={closeFind}
        inputRef={inputRef}
        commandGSteps={false}
        ids={FIND_BAR_IDS}
        labels={{
          placeholder: label("findInDiff"),
          previous: label("findPreviousMatch"),
          next: label("findNextMatch"),
          close: label("findClose"),
        }}
        icon={renderFindIcon}
      />
    </div>
  );
}

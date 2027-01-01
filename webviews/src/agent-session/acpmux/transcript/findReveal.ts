import { writeBoxScrollTop, writeScrollBy } from "../conversation/scrollController";
import { isPageHidden } from "../../../ui/visibleInterval";
import { FIND_ACTIVE_HIGHLIGHT } from "../conversation/chatFind";

/// Scrolls `scroller` so `range` sits a third of the way down its visible band (below `topInset`
/// px at its top and above `inset` px at its foot that floating chrome covers), when it is not
/// already within that band. `by` moves it: the transcript's ScrollController unless the caller
/// names another scroller's write.
export function scrollRangeIn(
  scroller: HTMLElement,
  range: Range,
  inset = 0,
  topInset = 0,
  by = (delta: number) => writeScrollBy(scroller, delta, "find"),
) {
  if (isPageHidden(scroller.ownerDocument)) return;
  const box = range.getBoundingClientRect();
  const view = scroller.getBoundingClientRect();
  const visibleTop = view.top + topInset;
  const visibleBottom = view.bottom - inset;
  if (box.top < visibleTop || box.bottom > visibleBottom) {
    const visibleHeight = Math.max(0, scroller.clientHeight - topInset - inset);
    by(box.top - visibleTop - visibleHeight / 3);
  }
}

/// Scrolls `range` into view in the scrollers between it and `transcript` (a command's capped
/// output scrolls on its own), innermost first; the transcript itself is left to the caller.
const SCROLLABLE_OVERFLOW_RE = /auto|scroll/;

export function scrollRangeInBoxes(transcript: HTMLElement, range: Range) {
  if (isPageHidden(transcript.ownerDocument)) return;
  for (let box = range.startContainer.parentElement; box && box !== transcript; box = box.parentElement)
    if (box.scrollHeight > box.clientHeight && SCROLLABLE_OVERFLOW_RE.test(getComputedStyle(box).overflowY))
      scrollRangeIn(box, range, 0, 0, (delta) => writeBoxScrollTop(box, box.scrollTop + delta));
}

/// How long Find keeps a new match in view while its groups open and the rows above it measure:
/// at least 600 ms and 36 frames, so a page the machine starves (fewer frames) still holds the
/// match through the measures that come late. A page hidden meanwhile draws no frames and finishes
/// the frames it has left once shown.
export const FIND_REVEAL_MS = 600;

export const FIND_REVEAL_FRAMES = 36;

/// ...and until the match has not moved for this many frames: on a starved page the fold it opened
/// measures for seconds, each measure pushing the match down.
export const FIND_REVEAL_STILL_FRAMES = 12;

/// A layout that never settles (a reply streaming above the match) ends the hold after this many.
export const FIND_REVEAL_MAX_FRAMES = 600;

/// The current Find match's range, if it is drawn.
export function findActiveRange(): Range | undefined {
  const highlights = (globalThis.CSS as unknown as { highlights?: Map<string, Set<Range>> } | undefined)?.highlights;
  const active = highlights?.get(FIND_ACTIVE_HIGHLIGHT);
  if (!active) return undefined;
  const first = active.values().next();
  return first.done ? undefined : first.value;
}

/// Where the current Find match sits in `scroller`'s content, if it is drawn.
export function findMatchOffset(scroller: HTMLElement): number | undefined {
  if (isPageHidden(scroller.ownerDocument)) return undefined;
  const range = findActiveRange();
  if (!range) return undefined;
  return range.getBoundingClientRect().top - scroller.getBoundingClientRect().top + scroller.scrollTop;
}

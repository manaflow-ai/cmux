import { createSharedResizeObserver } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useLayoutEffect } from "react";

// The composer hat's crown bar never draws one thing over another (Leo, 2026-12-08, on a narrow pane: "the composer
// hat not properly tucking away things when really small like the time/hide buttons side buttons"). Its badges, the
// clock and Hide and Panel were all fixed-width, so once the bar ran out of room the clock drew over the spinner and
// the buttons. Now the bar gives things up in one order, measured, never at a fixed width (a larger text size or a
// four-hour clock needs room sooner):
//
//   name    the title and the state word go (a sliver of a title reads as nothing)
//   units2  the clock keeps two units: "3h 57m 30s" reads "3h 57m"
//   units1  the clock keeps its leading unit: "3h"
//   tools   Hide and Panel fold into one More menu
//   time    the clock goes
//
// The badges, the spinner (or Stop) and the chevron always stay. Each step is a token on the bar's `data-fit`
// (crownHat.css hides by it), written on the element itself before paint, so a step never re-renders the hat or
// flickers. A step comes back only with LABELS_BACK px to spare, so a bar resized across a boundary never flaps.

/** The bar's steps, in the order it takes them. */
export const CROWN_FIT_STEPS = ["name", "units2", "units1", "tools", "time"] as const;

/** Room a lower step needs, past what it takes, before the bar goes back to it. */
const LABELS_BACK = 4;
/** A title narrower than this many of its own ems is cut to a sliver: the bar drops it whole. */
const NAME_MIN_EM = 4;

function levelOf(bar: HTMLElement): number {
  const fit = bar.dataset.fit;
  if (!fit) return 0;
  let count = 0;
  let inToken = false;
  for (let i = 0; i < fit.length; i += 1) {
    if (fit.charCodeAt(i) === 32) {
      inToken = false;
    } else if (!inToken) {
      inToken = true;
      count += 1;
    }
  }
  return count;
}

function setLevel(bar: HTMLElement, level: number): void {
  const value = CROWN_FIT_STEPS.slice(0, level).join(" ");
  if (!value) {
    if (bar.hasAttribute("data-fit")) bar.removeAttribute("data-fit");
  } else if (bar.dataset.fit !== value) bar.dataset.fit = value;
}

/** Whether `element` lays its content out in its own box, `slack` px to spare. Widths are layout widths (scroll and
 *  client), never client rects, so a zoomed composer (`--cmux-composer-zoom`) measures in one unit. */
function holds(element: Element | null, slack: number): boolean {
  if (!(element instanceof HTMLElement)) return true;
  return element.scrollWidth <= element.clientWidth + 0.5 - slack;
}

function crownFitsWithHead(bar: HTMLElement, head: Element | null, slack: number): boolean {
  // The head button shrinks (its title gives way) but its badges and clock never do: they would spill out of it
  // over the spinner and the buttons. The bar's own items (the state slot, the tools, the chevron) never shrink.
  if (!holds(head, slack) || !holds(bar, slack)) return false;
  if (bar.dataset.fit) return true;
  const name = bar.querySelector<HTMLElement>(".acpmux-crown__name");
  if (!name || name.scrollWidth <= name.clientWidth + 0.5) return true;
  const em = Number.parseFloat(getComputedStyle(name).fontSize) || 13;
  return name.clientWidth >= NAME_MIN_EM * em + slack;
}

/** Whether the bar at its current step draws everything it shows in its own room. */
export function crownFits(bar: HTMLElement, slack = 0): boolean {
  return crownFitsWithHead(bar, bar.querySelector(".acpmux-crown__head-btn"), slack);
}

/** Puts the bar at the fewest steps whose controls fit; returns that step. */
export function fitCrown(bar: HTMLElement): number {
  const now = Math.min(levelOf(bar), CROWN_FIT_STEPS.length);
  const head = bar.querySelector(".acpmux-crown__head-btn");
  // Fast path: inspect the current level before mutating `data-fit`. Because each step only hides
  // content (monotonically reducing required width), failing to fit at `now` rules out `0..now`,
  // and fitting without `LABELS_BACK` slack rules out stepping back to any `level < now`.
  if (now === 0) {
    if (crownFitsWithHead(bar, head, 0)) {
      setLevel(bar, 0);
      return 0;
    }
    for (let level = 1; level < CROWN_FIT_STEPS.length; level += 1) {
      setLevel(bar, level);
      if (crownFitsWithHead(bar, head, 0)) return level;
    }
    setLevel(bar, CROWN_FIT_STEPS.length);
    return CROWN_FIT_STEPS.length;
  }
  if (!crownFitsWithHead(bar, head, 0)) {
    for (let level = now + 1; level < CROWN_FIT_STEPS.length; level += 1) {
      setLevel(bar, level);
      if (crownFitsWithHead(bar, head, 0)) return level;
    }
    setLevel(bar, CROWN_FIT_STEPS.length);
    return CROWN_FIT_STEPS.length;
  }
  if (!crownFitsWithHead(bar, head, LABELS_BACK)) {
    setLevel(bar, now);
    return now;
  }
  for (let level = 0; level < now; level += 1) {
    setLevel(bar, level);
    if (crownFitsWithHead(bar, head, LABELS_BACK)) return level;
  }
  setLevel(bar, now);
  return now;
}

/** What the fit watches: the bar (the pane's width) and the parts whose own width changes with their words (a new
 *  title, the clock gaining a unit, a badge going to two digits). */
const WATCHED = ".acpmux-crown__head-btn, .acpmux-crown__name, .acpmux-crown__time, .acpmux-crown__lead-group";

/// Keeps `element` (the crown's `.acpmux-crown__bar`, from a callback ref) fitted while it is mounted.
export function useCrownFit(element: HTMLElement | null): void {
  useLayoutEffect(() => {
    if (!element) return;
    let frame = 0;
    let watchedDirty = false;
    let lastWidth = element.clientWidth;
    const fit = () => {
      frame = 0;
      if (watchedDirty) {
        watchedDirty = false;
        watch();
      }
      lastWidth = element.clientWidth;
      fitCrown(element);
    };
    const doc = element.ownerDocument;
    let pending = false;
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (typeof requestAnimationFrame !== "function") {
        fit();
        return;
      }
      if (!frame) frame = requestAnimationFrame(fit);
    };
    const onResize = () => {
      if (element.clientWidth !== lastWidth) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
        fit();
        return;
      }
      schedule();
    };
    fit();
    const resize = createSharedResizeObserver(onResize);
    resize.observe(element);
    const watched = new Set<Element>();
    const watch = () => {
      const now = new Set(element.querySelectorAll(WATCHED));
      for (const old of watched)
        if (!now.has(old)) {
          resize.unobserve(old);
          watched.delete(old);
        }
      for (const part of now)
        if (!watched.has(part)) {
          resize.observe(part);
          watched.add(part);
        }
    };
    watch();
    // Parts that come and go (the clock appearing, a badge, the tools). Not text: the clock's tick is a text change
    // and must never measure the bar each second; a tick that changes the clock's width resizes it, above.
    const mutation = new MutationObserver(() => {
      watchedDirty = true;
      schedule();
    });
    mutation.observe(element, { childList: true, subtree: true });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    return () => {
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
      resize.disconnect();
      mutation.disconnect();
    };
  }, [element]);
}

// A press in the app on a button of a captured row: `b<n>`, the row's nth button (readRow.ts).
import { pressables } from "./readRow";
import type { Capture } from "./drawn";

const isToggle = (node: Element) => node.hasAttribute("aria-expanded") || node.tagName === "SUMMARY";
const opened = (node: Element | undefined) =>
  node?.getAttribute("aria-expanded") === "true" ||
  (node?.tagName === "SUMMARY" && node.closest("details")?.open === true);

/** The row React has on screen, when it is mounted: `n` counts the same buttons in it. */
const onScreen = (capture: Capture) =>
  capture.whole
    ? document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(capture.row.id)}"]`)
    : null;

/**
 * Clicks the button in the row React has on screen, where its menu or confirm opens, else in the
 * captured copy. A disclosure is the copy's, which the app draws: the row on screen follows it.
 */
export function pressCaptured(capture: Capture, action: string, host: HTMLElement | undefined): void {
  const at = /^b(\d+)$/.exec(action)?.[1];
  if (at === undefined) return;
  const shown = onScreen(capture);
  const mine = host && pressables(host)[Number(at)];
  const theirs = shown ? pressables(shown)[Number(at)] : undefined;
  if (!mine || !isToggle(mine)) {
    (theirs ?? mine)?.click();
    return;
  }
  mine.click();
  requestAnimationFrame(() => {
    if (theirs?.isConnected && opened(theirs) !== opened(mine)) theirs.click();
  });
}

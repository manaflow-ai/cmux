// A press in the app on a button of a captured row: `b<n>`, the row's nth button (readRow.ts).
import { pressables } from "./readRow";
import { clickAt, type AppRect } from "./appRect";
import type { Capture, MetalEnv } from "./drawn";
import { metalOnly } from "./overTranscript";

const isToggle = (node: Element) =>
  (node.hasAttribute("aria-expanded") && !node.hasAttribute("aria-haspopup")) || node.tagName === "SUMMARY";
const opened = (node: Element | undefined) =>
  node?.getAttribute("aria-expanded") === "true" ||
  (node?.tagName === "SUMMARY" && node.closest("details")?.open === true);

/** The row React has on screen, when it is mounted: `n` counts the same buttons in it. */
const onScreen = (capture: Capture) =>
  capture.whole
    ? document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(capture.row.id)}"]`)
    : null;

let copying: MutationObserver | undefined;
/** Runs `copied` once `button` says that the clipboard took its words (conversation/CopyButton.tsx); any other never does. */
function onCopied(button: HTMLElement, copied: () => void): void {
  copying?.disconnect();
  copying = new MutationObserver((_, own) => {
    if (!button.hasAttribute("data-copied")) return;
    own.disconnect();
    copied();
  });
  copying.observe(button, { attributes: true, attributeFilter: ["data-copied"] });
}

/**
 * Clicks the button in the row React has on screen, where its menu or confirm opens, else in the
 * captured copy. A disclosure is the copy's, which the app draws: the row on screen follows it. `from`: where the app has
 * the button, for a menu to open there. `copied`: it was a Copy, and the clipboard took its words. `lay`: opens a Timeline.
 */
export function pressCaptured(
  capture: Capture,
  action: string,
  host: HTMLElement | undefined,
  copied: () => void,
  lay: MetalEnv["lay"],
  from?: AppRect,
): void {
  const at = /^b(\d+)$/.exec(action)?.[1];
  if (at === undefined) return;
  const shown = onScreen(capture);
  const mine = host && pressables(host)[Number(at)];
  if (mine?.matches(".cv-waterfall-toggle") && metalOnly()) return lay("timeline", capture.row);
  const theirs = shown ? pressables(shown)[Number(at)] : undefined;
  if (!mine || !isToggle(mine)) {
    const pressed = theirs ?? mine;
    if (pressed) onCopied(pressed, copied);
    if (pressed && from) clickAt(pressed, from);
    else pressed?.click();
    return;
  }
  mine.click();
  requestAnimationFrame(() => {
    if (theirs?.isConnected && opened(theirs) !== opened(mine)) theirs.click();
  });
}

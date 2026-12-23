// A press in the app on a button of a captured row: `b<n>`, the row's nth button (readRow.ts), or one of a received
// message's own by its name.
import { flushSync } from "react-dom";
import { pressables } from "./readRow";
import { clickAt, type AppRect } from "./appRect";
import type { Capture, MetalEnv } from "./drawn";
import { REPLY } from "./laid";
import { metalOnly } from "./overTranscript";
import type { MetalRow } from "./schema";

/** The name of who sent a message, which opens its chat. */
export const SENDER = "sender";
const NAMED: Partial<Record<string, string>> = {
  [SENDER]: "button.cv-agent-tag.is-open",
  [REPLY]: ".cv-received__reply",
};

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

export type CapturedPress = {
  capture: Capture;
  /** What the captured copy is drawn in. */
  host: HTMLElement | undefined;
  /** The app's row that has the button. */
  row: MetalRow | undefined;
  action: string;
  /** Where the app has it, for a menu to open there. */
  from: AppRect | undefined;
  /** It was a Copy, and the clipboard took its words. */
  copied: () => void;
  lay: MetalEnv["lay"];
};

const nthOf = (action: string | undefined) => /^b(\d+)$/.exec(action ?? "")?.[1];

/** The button in `root`, a transcript row: a named one in the line that `row` is of, where there are several. */
function buttonIn(root: HTMLElement | null | undefined, { row, action }: CapturedPress): HTMLElement | undefined {
  if (!root) return undefined;
  const all = pressables(root);
  const at = nthOf(action);
  if (at !== undefined) return all[Number(at)];
  const named = NAMED[action];
  const toggle = nthOf(row?.toggle);
  const line = toggle === undefined ? null : all[Number(toggle)]?.closest(".cv-agentmsg, .cv-received");
  return (named && (line ?? root).querySelector<HTMLElement>(named)) || undefined;
}

/**
 * Clicks the button in the row React has on screen, where its menu or confirm opens, else in the
 * captured copy. A disclosure is the copy's, which the app draws: the row on screen follows it. What
 * the app alone leaves room for is laid over its rows: a Timeline, the editor of an answer.
 */
export function pressCaptured(press: CapturedPress): void {
  const { capture, host, action, from, copied, lay } = press;
  const mine = buttonIn(host, press);
  if (metalOnly()) {
    if (mine?.matches(".cv-waterfall-toggle")) return lay("timeline", capture.row);
    if (action === REPLY) return answer(press, mine);
  }
  const theirs = buttonIn(onScreen(capture), press);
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

/** Opens the editor of an answer over the app's rows, with the keyboard in it. One that was left open has no button. */
function answer({ capture, lay }: CapturedPress, button: HTMLElement | undefined): void {
  flushSync(() => lay("reply", capture.row));
  flushSync(() => button?.click());
  const field = document.querySelector<HTMLElement>(".metal-edit textarea");
  // focus-route: the reader pressed Reply in the app and types next; an editor left open does not take the keyboard by itself.
  if (field !== document.activeElement) field?.focus();
}

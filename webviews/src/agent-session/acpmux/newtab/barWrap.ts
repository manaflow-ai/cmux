import type { RefObject } from "react";
import { useRowWrap } from "../composerRowFit";

// The New Tab card's bar is one grid row: +, the quiet row (the mode and the model), then the mic and Send
// (screen.css `.nt-input[data-split]`). In a narrow pane at a large text size even the quiet row's last step (the
// shield alone, the model's mark alone) can be wider than the room between + and the mic, and the row spilled out
// of the card to the left, its shield over + (Leo, 2026-12-08: "new tab page's composer gets messed up with its
// attachments and the permissions icon moving off"). Then the quiet row takes a line of its own under +, the mic
// and Send, as the chat's quiet row sits under its box, and its labels come back on the wider line.

function px(value: string): number {
  return Number.parseFloat(value) || 0;
}

/** The width `element` takes on its line, its margins included. */
function outer(element: Element | null): number {
  if (!(element instanceof HTMLElement)) return 0;
  const style = getComputedStyle(element);
  return element.offsetWidth + px(style.marginLeft) + px(style.marginRight);
}

/** The bar's room for the quiet row on the shared line: the card's bar less +, the mic and Send, and the gaps. */
export function newTabBarRoom(input: HTMLElement): number {
  const style = getComputedStyle(input);
  const plus = input.querySelector(".nt-split-plus");
  const pickers = input.querySelector(".nt-pickers");
  const gaps = 2 * px(style.columnGap);
  return input.clientWidth - px(style.paddingLeft) - px(style.paddingRight) - outer(plus) - outer(pickers) - gaps;
}

const inputOf = (foot: HTMLElement) => foot.closest<HTMLElement>(".nt-input[data-split]");

/// Wraps the New Tab card's quiet row (`foot`, its ComposerFoot) onto its own line when it has no room beside + and
/// the mic.
export function useNewTabBarWrap(foot: RefObject<HTMLElement | null>, key?: unknown): void {
  useRowWrap(foot, inputOf, newTabBarRoom, key);
}

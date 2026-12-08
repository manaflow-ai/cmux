// Session Info never flickers while the chat scrolls under it (Leo, 2026-11-03: "we NEED to have
// "dynamic" content such as the bottom running area + the session info thing not flicker EVER when
// im scrolling"). Where the panel lies over the transcript (over the chat's column, or pushed with
// part of its width over the chat's gutter), the rows and the scrollbar scrolled under it, blurred
// through its glass or seen through its unfilled body, changed its pixels on every scroll frame:
// 13 of 24 wheel steps painted a new image of it in Chromium and WebKit
// (test/running-chrome-scroll-steady.test.ts). The transcript now leaves the panel's box out, as it
// already leaves out the rows under the composer's stack (conversation.css `data-docked`): the
// panel's rectangle is cut from the scroller's clip, so what lies behind its glass is the pane, which
// does not move. The panel itself is unchanged.
//
// One ResizeObserver on the panel and the transcript's scroller (the panel's foot follows the
// composer; the chat narrows as a pushed panel slides in), set up while the panel shows and
// disconnected when it goes, plus a re-measure where its enter slide ends. It writes one shell
// property only when the cut changes. A section added or removed in the panel (Show more, a fold)
// re-measures at once too: WebKit told the ResizeObserver a frame or two late, and in those frames
// the chat showed through the panel's grown part (Lucas, 2026-11-06: "when first opening the show
// more, there is a weird animation glitch, as the window expands").
import { useLayoutEffect, type RefObject } from "react";

/// The shell property the transcript's scroller clips by (conversation.css `.acpmux-scroll`).
export const CHAT_CUT = "--acpmux-session-info-cut";

/// The transcript's scroller in the shell: the chat's own, not one in a side panel.
const SCROLLER = ".acpmux-main .acpmux-scroll";

type Box = { left: number; top: number; right: number; bottom: number };

/// The clip that leaves `panel` out of `scroller` (both viewport boxes), as a `clip-path` polygon in
/// the scroller's own px, or undefined when they do not overlap. The outer box and the hole are one
/// even-odd path, so the hole cuts and the rest shows.
export function chatCut(scroller: Box, panel: Box): string | undefined {
  const left = Math.max(panel.left, scroller.left) - scroller.left;
  const right = Math.min(panel.right, scroller.right) - scroller.left;
  const top = Math.max(panel.top, scroller.top) - scroller.top;
  const bottom = Math.min(panel.bottom, scroller.bottom) - scroller.top;
  if (right - left < 1 || bottom - top < 1) return undefined;
  const px = (n: number) => `${Math.round(n * 2) / 2}px`;
  const [l, r, t, b] = [left, right, top, bottom].map(px);
  return `polygon(evenodd, 0 0, 100% 0, 100% 100%, 0 100%, 0 0, ${l} ${t}, ${l} ${b}, ${r} ${b}, ${r} ${t}, ${l} ${t})`;
}

const ENTRY_PROPS = new Set(["opacity", "translate", "scale", "transform"]);

function isEntering(panel: HTMLElement): boolean {
  const presence = panel.getAttribute("data-presence");
  if (presence === "from") return true;
  if (presence !== "shown" || typeof panel.getAnimations !== "function") return false;
  return panel.getAnimations().some((animation) => {
    const property = (animation as CSSTransition).transitionProperty;
    return animation.playState === "running" && typeof property === "string" && ENTRY_PROPS.has(property);
  });
}

/// Cuts `frame`'s box out of the chat's transcript while `on`.
export function useChatCut(frame: RefObject<HTMLElement | null>, on: boolean, layout: unknown): void {
  useLayoutEffect(() => {
    const panel = frame.current;
    const shell = panel?.closest<HTMLElement>(".acpmux-shell");
    if (!on || !panel || !shell) return;
    let written: string | undefined;
    const write = (value: string | undefined) => {
      if (value === written) return;
      written = value;
      if (value) shell.style.setProperty(CHAT_CUT, value);
      else shell.style.removeProperty(CHAT_CUT);
    };
    const measure = () => {
      // Wait for the entry animation to settle before cutting the transcript underneath, so the
      // fading/scaling glass card glides smoothly over live text instead of punching a blank hole
      // on frame 1; once settled (or when motion is off), cut immediately for zero-flicker scroll.
      if (isEntering(panel)) {
        write(undefined);
        return;
      }
      const scroller = shell.querySelector<HTMLElement>(SCROLLER);
      write(scroller ? chatCut(scroller.getBoundingClientRect(), panel.getBoundingClientRect()) : undefined);
    };
    measure();
    // The panel opens sliding/scaling in (ui/presence.ts), which moves it without resizing it:
    // the cut installs once the enter transition settles.
    panel.addEventListener("transitionend", measure);
    panel.addEventListener("transitioncancel", measure);
    if (typeof ResizeObserver !== "function")
      return () => {
        panel.removeEventListener("transitionend", measure);
        panel.removeEventListener("transitioncancel", measure);
        write(undefined);
      };
    const observer = new ResizeObserver(measure);
    observer.observe(panel);
    const scroller = shell.querySelector<HTMLElement>(SCROLLER);
    if (scroller) observer.observe(scroller);
    // Nodes added or removed in the panel: measured in the same task as the change, before it paints.
    const content = typeof MutationObserver === "function" ? new MutationObserver(measure) : undefined;
    content?.observe(panel, { childList: true, subtree: true });
    return () => {
      panel.removeEventListener("transitionend", measure);
      panel.removeEventListener("transitioncancel", measure);
      observer.disconnect();
      content?.disconnect();
      write(undefined);
    };
  }, [frame, on, layout]);
}

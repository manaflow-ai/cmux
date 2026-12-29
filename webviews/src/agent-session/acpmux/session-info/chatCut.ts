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
import { observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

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
  const l = `${Math.round(left * 2) / 2}px`;
  const r = `${Math.round(right * 2) / 2}px`;
  const t = `${Math.round(top * 2) / 2}px`;
  const b = `${Math.round(bottom * 2) / 2}px`;
  return `polygon(evenodd, 0 0, 100% 0, 100% 100%, 0 100%, 0 0, ${l} ${t}, ${l} ${b}, ${r} ${b}, ${r} ${t}, ${l} ${t})`;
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
    let cachedScroller = shell.querySelector<HTMLElement>(SCROLLER);
    const getScroller = () => {
      if (!cachedScroller || !cachedScroller.isConnected) {
        cachedScroller = shell.querySelector<HTMLElement>(SCROLLER);
      }
      return cachedScroller;
    };
    const prepareMeasure = (): (() => void) | undefined => {
      const scroller = getScroller();
      if (!scroller) {
        if (written === undefined) return;
        return () => write(undefined);
      }
      const scrollerRect = scroller.getBoundingClientRect();
      // Ignore 0x0 hidden-tab collapse so hiding a tab preserves --acpmux-session-info-cut.
      if (scrollerRect.width <= 0 && scrollerRect.height <= 0) return;
      const next = chatCut(scrollerRect, panel.getBoundingClientRect());
      if (next === written) return;
      return () => write(next);
    };
    const measure = () => prepareMeasure()?.();
    const doc = panel.ownerDocument;
    let pending = false;
    const onResize = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      return prepareMeasure();
    };
    const onChange = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      measure();
    };
    onChange();
    // The panel opens sliding in (ui/presence.ts), which moves it without resizing it: the cut is
    // measured again where the slide ends, or it stays at the enter offset. Ignore child transitions
    // (buttons, pills, spinners) inside the panel.
    const onTransitionEnd = (event: Event) => {
      if (event.target === panel) onChange();
    };
    panel.addEventListener("transitionend", onTransitionEnd);
    const scroller = getScroller();
    const stopResize = observeElementsResize([panel, scroller], onResize);
    // Nodes added or removed in the panel: measured in the same task as the change, before it paints.
    const content = typeof MutationObserver === "function" ? new MutationObserver(onChange) : undefined;
    const observeContent = () => content?.observe(panel, { childList: true, subtree: true });
    if (!isPageHidden(doc)) observeContent();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        content?.disconnect();
        pending = true;
        return;
      }
      observeContent();
      if (pending) {
        pending = false;
        measure();
      }
    }, doc);
    return () => {
      stopVisibility();
      panel.removeEventListener("transitionend", onTransitionEnd);
      stopResize();
      content?.disconnect();
      write(undefined);
    };
  }, [frame, on, layout]);
}

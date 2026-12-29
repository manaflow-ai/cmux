import { useLayoutEffect, useRef, useState, type RefObject } from "react";
import { createSharedResizeObserver, hasDeliveredInitialResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { flushSync } from "react-dom";
import { TAB_ROW_ACCESSORY } from "./tabRow";

/// One quick-action button's share of the row at the default interface size: its 24px square and
/// the 2px gap (header.css). useHeaderFold measures the real pitch, which scales with the interface
/// and the density; this is the fallback before a tool is laid out.
export const HEADER_TOOL_PITCH = 26;

/// The room the header's leading part keeps beside the tools: the title, or the pane's tabs when
/// the tools sit in the tab row (header/tabRow.ts), so a narrow pane still shows one of them.
export const HEADER_LEADING_RESERVE = 120;

/// How many of the `count` trailing quick-action buttons fold into "..." so the tools fit `room`
/// (the header's content width less the leading reserve). `toolsWidth` is the tools' width with
/// `folded` buttons already folded, so the answer does not depend on the last one: no flip-flop
/// at the edge (Leo 2026-10-24: "they're cut off here ... things dont get cut off, things look
/// proper when you have multiple tabs").
export function headerFoldCount(
  toolsWidth: number,
  folded: number,
  room: number,
  count: number,
  pitch = HEADER_TOOL_PITCH,
): number {
  const step = pitch > 0 ? pitch : HEADER_TOOL_PITCH;
  const full = toolsWidth + folded * step;
  if (count <= 0 || full <= room) return 0;
  return Math.min(count, Math.ceil((full - room) / step));
}

/// One tool's square plus the gap after it, as laid out now: the pitch grows with the interface
/// size and the density (Leo 2026-11-04: "so all those things are proportional").
/// Only a square tool counts: the worktree pill, the PR chip and a counted inbox share the
/// .acpmux-header-tool class at their text's width, and a pitch read from them would keep buttons
/// folded long after the pane widens. With every quick action folded, the "..." square stands in.
export function measuredPitch(tools: HTMLElement): number {
  const tool =
    tools.querySelector<HTMLElement>("[data-quick-action]") ?? tools.querySelector<HTMLElement>(".acpmux-header-more");
  if (!tool) return HEADER_TOOL_PITCH;
  const width = tool.getBoundingClientRect().width;
  return width > 0 ? width + px(getComputedStyle(tools).columnGap) : HEADER_TOOL_PITCH;
}

const px = (value: string) => Number.parseFloat(value) || 0;

/// A pane's fold as the divider moves (Leo, 2026-11-29: "i feel like when things get small, its browser icon then
/// terminal icon should gradually just shrink out of view, leaving only the session info, then leaving only hte
/// ellipsis"): `fold` items are gone, and the next one in the fold order is `shrink` px narrower than its pitch, so the
/// row loses exactly the overflow on every step instead of a whole button at a threshold. `over` is how far the
/// row's natural width (nothing folded or shrunk) passes its room.
export function headerFoldPlan(
  over: number,
  count: number,
  pitch: number | readonly number[] = HEADER_TOOL_PITCH,
): { fold: number; shrink: number } {
  // Each item's own share of the row (the panel toggle need not be a quick action's square): one pitch for all, or
  // one per item in fold order.
  const step = (index: number) => {
    const value = typeof pitch === "number" ? pitch : (pitch[index] ?? HEADER_TOOL_PITCH);
    return value > 0 ? value : HEADER_TOOL_PITCH;
  };
  if (count <= 0 || over <= 0) return { fold: 0, shrink: 0 };
  let fold = 0;
  let left = over;
  while (fold < count && left >= step(fold)) left -= step(fold++);
  return { fold, shrink: fold < count ? left : 0 };
}

/// The element of fold-order entry `id` in the header's tools: a quick action's button, or the panel toggle
/// (Session Info or the summary, PanelToggle.tsx) for ``HEADER_FOLD_PANEL``.
export const HEADER_FOLD_PANEL = "panel";
const foldTarget = (tools: HTMLElement, id: string) =>
  tools.querySelector<HTMLElement>(
    id === HEADER_FOLD_PANEL ? ".acpmux-header-panel-toggle" : `[data-quick-action="${id}"]`,
  );

/// How many of `order` (the fold order: the first folds first) do not fit the header the `tools` ref sits in.
/// The one at the edge shrinks by the rest of the overflow, written straight on its element from the resize
/// observer, between the browser's layout and its paint: a divider step redraws no React tree, and the row's
/// trailing "..." stays on the pane's edge in the same frame (Leo, 2026-11-29: "it just simply doesnt follow the
/// divider when moving"). React draws again only when a whole item folds or comes back.
export function useHeaderFold(tools: RefObject<HTMLElement | null>, order: readonly string[]): number {
  const count = order.length;
  const key = order.join(" ");
  const [fold, setFold] = useState(0);
  const folded = useRef(0);
  useLayoutEffect(() => {
    folded.current = Math.min(fold, count);
  }, [fold, count]);
  useLayoutEffect(() => {
    // The header's row holds the tools inside its trailing group (App's presence stack and inline
    // status beside them): that group is what must fit. Outside a chat header (a gallery frame
    // that sizes to its content) nothing folds: there is no pane edge to cut the tools off.
    let element = tools.current;
    const header = element?.closest<HTMLElement>(".acpmux-header");
    while (element && header && element.parentElement !== header) element = element.parentElement;
    const ids = key ? key.split(" ") : [];
    let shrunk: { target: HTMLElement; px: number; base: number; step: number } | undefined;
    const unshrink = () => {
      if (!shrunk) return;
      shrunk.target.removeAttribute("data-header-shrink");
      shrunk.target.style.removeProperty("--acpmux-fold-shrink");
      shrunk.target.style.removeProperty("--acpmux-fold-base");
      shrunk.target.style.removeProperty("--acpmux-fold-left");
      shrunk = undefined;
    };
    if (!element || !header || ids.length <= 0 || typeof ResizeObserver === "undefined") {
      setFold(0);
      return;
    }
    const row = element;
    const shares = new Map<string, { width: number; step: number }>();
    const steps: number[] = [];
    let observing = false;
    let initFrame = 0;
    const prepareMeasure = (): (() => void) | undefined => {
      // A header not laid out (a hidden/parked pane) has no width to fit: preserve the last fold state
      // so hiding a narrow pane never unfolds every button and flashes on tab return.
      if (header.clientWidth <= 0) return;
      const style = getComputedStyle(header);
      const room =
        header.clientWidth -
        px(style.paddingLeft) -
        px(style.paddingRight) -
        px(style.columnGap) -
        HEADER_LEADING_RESERVE;
      // The row's accessories (tabRow.ts TAB_ROW_ACCESSORY) take only the room the tools leave:
      // a button never folds to make room for one (Leo, 2026-11-22: "the icons on the top right have gotten
      // displaced due to putting things on a line").
      let width = row.getBoundingClientRect().width;
      const gap = px(getComputedStyle(row).columnGap);
      const accessories = row.querySelectorAll<HTMLElement>(`[${TAB_ROW_ACCESSORY}]`);
      for (let i = 0; i < accessories.length; i += 1) {
        const box = accessories[i]!.getBoundingClientRect().width;
        if (box > 0) width -= box + gap;
      }
      const currentTools = tools.current;
      const pitch = currentTools ? measuredPitch(currentTools) : HEADER_TOOL_PITCH;
      const currentFolded = folded.current;
      // Each item's share as last drawn whole: the panel toggle can be wider than a quick action's square, and
      // counting it as one square brought it back into a row it did not fit, which folded it again a frame later.
      let foldedWidth = 0;
      for (let index = 0; index < ids.length; index += 1) {
        const id = ids[index]!;
        if (index >= currentFolded && currentTools) {
          const item = foldTarget(currentTools, id);
          if (item && item !== shrunk?.target) {
            const box = item.getBoundingClientRect().width;
            if (box > 0) shares.set(id, { width: box, step: box + gap });
          }
        }
        const step = shares.get(id)?.step ?? pitch;
        steps[index] = step;
        if (index < currentFolded) foldedWidth += step;
      }
      // The row's natural width, whatever is folded or shrunk now: the answer never depends on the last
      // one, so there is no flip-flop at an edge.
      const natural = width + foldedWidth + (shrunk?.px ?? 0);
      const plan = headerFoldPlan(natural - room, ids.length, steps);
      const foldChanged = plan.fold !== folded.current;
      // Rounded to a device pixel's quarter: a sub-pixel width change on every step would lay the row out again
      // for nothing.
      const shrink = Math.round(plan.shrink * 4) / 4;
      const share = shares.get(ids[plan.fold]!) ?? { width: pitch - gap, step: pitch };
      const preTarget =
        !foldChanged && plan.shrink > 0 && tools.current ? foldTarget(tools.current, ids[plan.fold]) : null;
      if (
        !foldChanged &&
        ((!preTarget && !shrunk) ||
          (shrunk &&
            shrunk.target === preTarget &&
            shrunk.px === shrink &&
            shrunk.base === share.width &&
            shrunk.step === share.step))
      ) {
        return;
      }
      const syncCommit = observing;
      const toolsNode = tools.current;
      const apply = () => {
        // The observer reports between the browser's layout and its paint: commit the fold in Phase 2,
        // so sibling observers read clean layout in Phase 1 and the folded row draws in the same frame.
        if (plan.fold !== folded.current) {
          if (syncCommit) flushSync(() => setFold(plan.fold));
          else setFold(plan.fold);
        }
        const target = plan.shrink > 0 && toolsNode ? foldTarget(toolsNode, ids[plan.fold]) : null;
        if (shrunk && shrunk.target !== target) unshrink();
        if (!target) return;
        if (
          shrunk &&
          shrunk.target === target &&
          shrunk.px === shrink &&
          shrunk.base === share.width &&
          shrunk.step === share.step
        ) {
          return;
        }
        if (!target.hasAttribute("data-header-shrink")) target.setAttribute("data-header-shrink", "");
        target.style.setProperty("--acpmux-fold-base", `${share.width}px`);
        target.style.setProperty("--acpmux-fold-shrink", `${shrink}px`);
        target.style.setProperty("--acpmux-fold-left", `${Math.max(0, 1 - shrink / share.step)}`);
        shrunk = { target, px: shrink, base: share.width, step: share.step };
      };
      return apply;
    };
    // No read in this layout effect. Here it forced a style and layout of the whole page in the
    // middle of a chat's first commit, before the transcript placed its rows (about 19 ms of an
    // attach, goal chat-attach-p95). The observer's first report, which observe() always sends,
    // comes after the browser's own layout of that frame, where these reads cost nothing extra.
    const doc = header.ownerDocument;
    let pending = false;
    const onResize = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      return prepareMeasure();
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (initFrame) {
          cancelAnimationFrame(initFrame);
          initFrame = 0;
          pending = true;
        }
        return;
      }
      if (pending) {
        pending = false;
        prepareMeasure()?.();
      }
    }, doc);
    const alreadyDelivered = hasDeliveredInitialResize(header) && hasDeliveredInitialResize(row);
    const observer = createSharedResizeObserver(onResize);
    observer.observe(header);
    observer.observe(row);
    observing = true;
    if (alreadyDelivered) {
      if (isPageHidden(doc)) {
        pending = true;
      } else if (typeof requestAnimationFrame === "function") {
        initFrame = requestAnimationFrame(() => {
          initFrame = 0;
          if (isPageHidden(doc)) {
            pending = true;
            return;
          }
          prepareMeasure()?.();
        });
      }
    }
    return () => {
      if (initFrame) cancelAnimationFrame(initFrame);
      stopVisibility();
      observer.disconnect();
      unshrink();
    };
  }, [tools, key]);
  return Math.min(fold, count);
}

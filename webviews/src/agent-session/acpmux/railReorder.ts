// A drag that moves a harness tab along the model picker's rail (QuickModelColumns.tsx,
// QuickModelMenu.tsx; Lucas 2026-11-25: "make it so that the harnesses are re-arrangeable in the
// model picker (excluding star)"). A press on a tab that moves past a few pixels lifts it: it follows
// the pointer along the rail, the tabs it passes slide aside, and the rail scrolls when the pointer
// nears its edge. Release drops it there (`onDrop`, the new place among the movable tabs); Escape,
// or a release where it started, puts it back. The drag moves the tabs with transforms on the DOM
// itself, read once at its start, so a move renders nothing; only the drop changes React state.
// Starred is never movable and never moves: it carries no `data-movable`.
import type { PointerEvent as ReactPointerEvent } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// How far a press moves, in px, before it is a drag rather than a click.
const DRAG_START = 4;
/// How near the rail's visible edge the pointer scrolls it, in px, and how fast at the edge (px per frame).
const EDGE = 28;
const EDGE_SPEED = 10;
const NOOP = () => {};
const CLICK_GUARD_OPTIONS: AddEventListenerOptions = { capture: true, once: true };

/** Starts a possible drag of the movable tab the pointer pressed. `axis` is the rail's direction. */
export function startRailDrag(
  event: ReactPointerEvent<HTMLElement>,
  axis: "x" | "y",
  onDrop: (key: string, to: number) => void,
): void {
  if (event.button !== 0 || event.ctrlKey) return;
  const tab = event.currentTarget;
  const key = tab.dataset.tabKey;
  const rail = tab.parentElement;
  if (!key || !rail || !tab.hasAttribute("data-movable")) return;
  const tabs: HTMLElement[] = [];
  let from = -1;
  const children = rail.children;
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.hasAttribute("data-movable")) {
      if (child === tab) from = tabs.length;
      tabs.push(child as HTMLElement);
    }
  }
  if (from < 0) return;
  const pointer = event.pointerId;
  const doc = tab.ownerDocument;
  const win = doc.defaultView;
  if (!win) return;
  // Every read before any write: the tabs' places along the rail in its scrolled content.
  const y = axis === "y";
  const box = rail.getBoundingClientRect();
  const scrollAt = () => (y ? rail.scrollTop : rail.scrollLeft);
  const startScroll = scrollAt();
  const centers: number[] = [];
  let firstEnd = 0;
  let secondStart = 0;
  let fromSize = 0;
  for (let i = 0; i < tabs.length; i += 1) {
    const rect = tabs[i]!.getBoundingClientRect();
    const start = (y ? rect.top - box.top : rect.left - box.left) + startScroll;
    const size = y ? rect.height : rect.width;
    if (i === 0) firstEnd = start + size;
    else if (i === 1) secondStart = start;
    if (i === from) fromSize = size;
    centers.push(start + size / 2);
  }
  // The step a passed tab slides: the lifted tab's size and the gap after it.
  const gap = tabs.length > 1 ? Math.max(0, secondStart - firstEnd) : 0;
  const step = fromSize + gap;
  const origin = y ? event.clientY : event.clientX;
  let pointerAt = origin;
  let lifted = false;
  let to = from;
  let lastTo = -1;
  let frame = 0;
  let moveFrame = 0;
  let pendingMove = false;
  let pendingEdge = false;
  const shift = (px: number) => (y ? `translate3d(0, ${px}px, 0)` : `translate3d(${px}px, 0, 0)`);

  const place = () => {
    const moved = pointerAt - origin + (scrollAt() - startScroll);
    // The lifted tab's center stays between the first and the last movable tab's.
    const center = Math.min(centers[centers.length - 1]!, Math.max(centers[0]!, centers[from]! + moved));
    const offset = center - centers[from]!;
    let nearest = 0;
    let bestDist = Math.abs(centers[0]! - center);
    for (let index = 1; index < centers.length; index += 1) {
      const dist = Math.abs(centers[index]! - center);
      if (dist < bestDist) {
        bestDist = dist;
        nearest = index;
      }
    }
    to = nearest;
    tab.style.transform = shift(offset);
    if (to !== lastTo) {
      lastTo = to;
      for (let index = 0; index < tabs.length; index += 1) {
        if (index === from) continue;
        const by =
          from < to && index > from && index <= to ? -step : to < from && index >= to && index < from ? step : 0;
        tabs[index]!.style.transform = by ? shift(by) : "";
      }
    }
  };

  const runMove = () => {
    moveFrame = 0;
    if (!lifted) return;
    if (isPageHidden(doc)) {
      pendingMove = true;
      return;
    }
    pendingMove = false;
    place();
  };

  const scheduleMove = () => {
    if (isPageHidden(doc)) {
      pendingMove = true;
      return;
    }
    if (!moveFrame) moveFrame = win.requestAnimationFrame(runMove);
  };

  const scheduleEdge = () => {
    if (isPageHidden(doc)) {
      pendingEdge = true;
      return;
    }
    if (!frame) frame = win.requestAnimationFrame(scrollEdge);
  };

  // Near the rail's edge, scroll it each frame while the pointer stays there. A rail the menu took
  // away (it closed under the drag) ends the drag.
  const scrollEdge = () => {
    frame = 0;
    if (!lifted) return;
    if (isPageHidden(doc)) {
      pendingEdge = true;
      return;
    }
    pendingEdge = false;
    if (!rail.isConnected) {
      finish(false, false);
      return;
    }
    const near = pointerAt - (y ? box.top : box.left);
    const length = y ? box.height : box.width;
    const by =
      near < EDGE
        ? -EDGE_SPEED * (1 - near / EDGE)
        : near > length - EDGE
          ? EDGE_SPEED * (1 - (length - near) / EDGE)
          : 0;
    if (!by) return;
    const was = scrollAt();
    if (y) rail.scrollTop += by;
    else rail.scrollLeft += by;
    // At its end the rail scrolls no further: nothing moves until the pointer does.
    if (scrollAt() === was) return;
    place();
    scheduleEdge();
  };

  const stopVisibility =
    typeof doc.addEventListener === "function"
      ? onPageVisibilityChange((hidden) => {
          if (hidden) {
            if (moveFrame) {
              win.cancelAnimationFrame(moveFrame);
              moveFrame = 0;
              pendingMove = true;
            }
            if (frame) {
              win.cancelAnimationFrame(frame);
              frame = 0;
              pendingEdge = true;
            }
          } else if (lifted) {
            if (pendingMove) {
              pendingMove = false;
              scheduleMove();
            }
            if (pendingEdge) {
              pendingEdge = false;
              scheduleEdge();
            }
          }
        }, doc)
      : NOOP;

  /// `drop`: the release places the tab. `guard`: a click is still to come from this press (a release,
  /// or Escape with the button still down), which must not pick the tab.
  const finish = (drop: boolean, guard = true) => {
    stopVisibility();
    win.removeEventListener("pointermove", move, true);
    win.removeEventListener("pointerup", up, true);
    win.removeEventListener("pointercancel", cancel, true);
    win.removeEventListener("keydown", key_, true);
    win.removeEventListener("blur", blur);
    if (frame) win.cancelAnimationFrame(frame);
    frame = 0;
    pendingEdge = false;
    const hadPendingMove = Boolean(moveFrame) || pendingMove;
    if (moveFrame) {
      win.cancelAnimationFrame(moveFrame);
      moveFrame = 0;
    }
    pendingMove = false;
    if (hadPendingMove && drop && lifted) place();
    if (!lifted) return;
    // The click the release makes on the tab is the drag's, never a pick of the tab. The next click
    // anywhere ends this guard; one elsewhere goes on as usual. A cancelled press (pointercancel, the
    // window losing focus) makes no click, so it sets no guard: the next click on the tab is the
    // person's own.
    if (guard)
      win.addEventListener(
        "click",
        (click) => {
          if (click.target instanceof win.Node && tab.contains(click.target)) {
            click.preventDefault();
            click.stopPropagation();
          }
        },
        CLICK_GUARD_OPTIONS,
      );
    rail.removeAttribute("data-reordering");
    tab.removeAttribute("data-lifted");
    for (let i = 0; i < tabs.length; i += 1) tabs[i]!.style.transform = "";
    if (drop && to !== from) onDrop(key, to);
  };
  const move = (next: PointerEvent) => {
    if (next.pointerId !== pointer) return;
    pointerAt = y ? next.clientY : next.clientX;
    if (!lifted) {
      if (Math.abs(pointerAt - origin) < DRAG_START) return;
      lifted = true;
      rail.setAttribute("data-reordering", "");
      tab.setAttribute("data-lifted", "");
    }
    next.preventDefault();
    scheduleMove();
    scheduleEdge();
  };
  const up = (next: PointerEvent) => {
    if (next.pointerId === pointer) finish(true);
  };
  const cancel = (next: PointerEvent) => {
    if (next.pointerId === pointer) finish(false, false);
  };
  const key_ = (next: KeyboardEvent) => {
    if (next.key !== "Escape" || !lifted || next.defaultPrevented || next.isComposing || next.keyCode === 229) return;
    if (next.metaKey || next.ctrlKey || next.altKey || next.shiftKey) return;
    // The menu's own Escape (close) waits: this one only puts the tab back.
    next.preventDefault();
    next.stopPropagation();
    finish(false);
  };
  win.addEventListener("pointermove", move, true);
  win.addEventListener("pointerup", up, true);
  win.addEventListener("pointercancel", cancel, true);
  win.addEventListener("keydown", key_, true);
  // The window lost focus mid-drag (another app, another window): its release may never come here.
  const blur = () => finish(false, false);
  win.addEventListener("blur", blur);
}

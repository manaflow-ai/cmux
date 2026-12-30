// Dragging a staged chip along the attachment strip moves it, and the prompt sends its attachments
// in the strip's order (Leo, 2026-10-24: "we ought to be able to drag and reorder images if we're
// seeing the non-inline attachment composer"). Pointer events, not HTML drag and drop: a drag here
// never carries files, so the page's file drop (attachments.ts installFileDropLifecycle) and its
// overlay never see it. Option-Left and Option-Right move the focused chip from the keyboard.
//
// It looks like a drag and drop (Leo, 2026-10-26: "there's no click-and-drag animation or whatever.
// Like, it has to just look like a drag-and-drop"): the lifted chip rides under the pointer, the
// chips it passes slide out of its way, and on release it settles into its slot. Reduce Motion keeps
// the chip under the pointer and the jump, with no slide or settle.
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { MOTION_MS } from "../../../motion/scale.generated";
import { reducedMotion } from "../threadMinimap/scrollMotion";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// How far the pointer moves before a press becomes a drag; less is a click (open, remove).
export const DRAG_SLOP_PX = 4;

/// How far past the strip's top or bottom edge a dragged chip goes before it leaves the strip: the
/// host then drags its picture out to another app (attachmentImageCopy.ts), as one from the
/// transcript does.
export const TEAR_OFF_PX = 24;

/// Whether the pointer at (`x`, `y`) has left the strip `bounds` far enough to drag out: past its top
/// or bottom by ``TEAR_OFF_PX``, or out of the page (`width` by `height`) altogether.
export function tornOff(
  x: number,
  y: number,
  bounds: { top: number; bottom: number },
  width: number,
  height: number,
): boolean {
  return y < bounds.top - TEAR_OFF_PX || y > bounds.bottom + TEAR_OFF_PX || x < 0 || y < 0 || x > width || y > height;
}

/// A chip's content opened in place under its face (ContentChip.tsx), never a place a drag starts.
const OPENED_CONTENT = ".acpmux-paste-chip__panel";

/// The slot of each staged chip in the strip: `data-attachment-index`, its chip inside it (an index,
/// so the page never carries a chip's id, which may hold a file's name).
const SLOT = "[data-attachment-index]";

/// The index a chip dragged to `x` goes to, among `centers` (the other chips' horizontal centers in
/// the strip's order, the dragged one left out). Right to left the strip's order runs leftward.
export function dropIndex(x: number, centers: readonly number[], rtl = false): number {
  const before = centers.findIndex((center) => (rtl ? x > center : x < center));
  return before < 0 ? centers.length : before;
}

/// How long a passed chip slides to its new slot, and the dragged one settles into its own.
export const SLIDE_MS = MOTION_MS.standard;
const SLIDE_EASING = "cubic-bezier(0.2, 0, 0, 1)";

/// How far the dragged chip sits from its slot so it stays under the pointer: the pointer at
/// `pointerX`, grabbed `grab` from the chip's left edge, the slot's left edge at `slotLeft`. It stays
/// inside the strip (`min`..`max`, its edges, which clip what overflows), `width` being its own.
export function followOffset(
  pointerX: number,
  grab: number,
  slotLeft: number,
  width: number,
  min: number,
  max: number,
): number {
  const left = Math.max(min, Math.min(pointerX - grab, max - width));
  return left - slotLeft;
}

/// Each chip that moved between two layouts and how far: `before` and `after` are left edges by id.
/// The slide starts a chip `delta` back from its new slot and runs to it.
export function slides(
  before: ReadonlyMap<string, number>,
  after: ReadonlyMap<string, number>,
  skip?: string,
): { id: string; delta: number }[] {
  const out: { id: string; delta: number }[] = [];
  for (const [id, left] of after) {
    const was = before.get(id);
    if (id === skip || was === undefined) continue;
    const delta = was - left;
    if (Math.abs(delta) >= 0.5) out.push({ id, delta });
  }
  return out;
}

/// Slides `chip` from `delta` back to its slot, additively over whatever already moves it.
function slide(chip: HTMLElement, delta: number) {
  chip.animate?.([{ translate: `${delta}px 0` }, { translate: "0 0" }], {
    duration: SLIDE_MS,
    easing: SLIDE_EASING,
    composite: "add",
  });
}

/// Ends every slide and settle on `chip` at once (the ones this file starts: script animations, never
/// the chip's own CSS animations or transitions, which may loop).
function finishSlides(chip: HTMLElement) {
  for (const animation of chip.getAnimations?.() ?? [])
    if (!(animation instanceof CSSAnimation) && !(animation instanceof CSSTransition)) animation.finish();
}

/// The chip inside a slot: what moves on screen (the slot itself draws nothing, display: contents).
const chipOf = (slot: HTMLElement) => slot.querySelector<HTMLElement>(".acpmux-attachment") ?? slot;

/// The staged chip for `id` in `strip`, looked up directly by its slot index without scanning every chip.
function chipAt(strip: HTMLElement, ids: readonly string[], id: string): HTMLElement | undefined {
  const index = ids.indexOf(id);
  if (index < 0) return undefined;
  const slot = strip.querySelector<HTMLElement>(`[data-attachment-index="${index}"]`);
  return slot ? chipOf(slot) : undefined;
}

/// Writes `chip.style.translate` only when the value actually changes.
function setChipTranslate(chip: HTMLElement, value: string) {
  if (chip.style.translate !== value) chip.style.translate = value;
}

/// Each staged chip of `strip` by id, in the strip's order.
function chipsById(strip: HTMLElement, ids: readonly string[]): Map<string, HTMLElement> {
  const chips = new Map<string, HTMLElement>();
  for (const slot of strip.querySelectorAll<HTMLElement>(SLOT)) {
    const id = ids[Number(slot.dataset.attachmentIndex)];
    if (id !== undefined) chips.set(id, chipOf(slot));
  }
  return chips;
}

/// How far `chip` is drawn from its slot now: the drag's own offset plus any slide still running
/// (its computed `translate`), 0 when none.
function translateOf(chip: HTMLElement): number {
  return Number.parseFloat(getComputedStyle(chip).translate) || 0;
}

/// Each chip's left edge where its slot puts it (a running slide and the dragged chip's offset left
/// out). Slides run additively (composite "add"), so one that starts from a slot measured this way
/// takes over from a slide still running without a jump.
function slotLefts(chips: ReadonlyMap<string, HTMLElement>): Map<string, number> {
  const lefts = new Map<string, number>();
  for (const [id, chip] of chips) lefts.set(id, chip.getBoundingClientRect().left - translateOf(chip));
  return lefts;
}

/// `ids` with `id` moved to `index` (counted without it).
export function moved(ids: readonly string[], id: string, index: number): string[] {
  const rest: string[] = [];
  for (let i = 0; i < ids.length; i += 1) {
    const other = ids[i]!;
    if (other !== id) rest.push(other);
  }
  if (rest.length === ids.length) return rest;
  rest.splice(Math.max(0, Math.min(index, rest.length)), 0, id);
  return rest;
}

/// `list` with the attachment `id` moved to `index`: what a strip's `onReorder` does to the chips.
export function reordered<T extends { id: string }>(list: readonly T[], id: string, index: number): T[] {
  const rest: T[] = [];
  let target: T | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const item = list[i]!;
    if (item.id === id) target = item;
    else rest.push(item);
  }
  if (target === undefined) return rest;
  rest.splice(Math.max(0, Math.min(index, rest.length)), 0, target);
  return rest;
}

/// Wires the strip's drag to reorder. `onReorder(id, index)` moves a chip (unset: chips stay put).
/// Returns the ref for the strip and the id of the chip being dragged.
function trySetPointerCapture(element: HTMLElement, pointerId: number) {
  try {
    // Held past the strip's edges, so its moves still come here for a drag out.
    element.setPointerCapture?.(pointerId);
  } catch {
    // No active pointer to capture (a synthetic one): the drag goes on without capture.
  }
}

export function useStripReorder(
  ids: readonly string[],
  onReorder?: (id: string, index: number) => void,
  /// A press on chip `id` dragged out of the strip (``tornOff``): true when it took the drag (a
  /// picture the host now drags out), which ends the reorder; false leaves the press to it.
  onDragOut?: (id: string) => boolean,
): { ref: (element: HTMLElement | null) => void; dragging: string | undefined } {
  const [strip, setStrip] = useState<HTMLElement | null>(null);
  const [dragging, setDragging] = useState<string>();
  const live = useRef({ ids, onReorder, onDragOut });
  /// The drag on screen: the chip that rides the pointer, where the pointer is, and where it was
  /// grabbed (from the chip's left edge).
  const ride = useRef<{ id: string; pointerX: number; grab: number }>(undefined);
  /// Every chip's slot before the move just asked for (a drag's or the arrows'), for the slides.
  const before = useRef<Map<string, number>>(undefined);
  /// Puts the dragged chip under the pointer from wherever its slot is now.
  const follow = useRef<() => void>(() => {});
  useLayoutEffect(() => {
    live.current = { ids, onReorder, onDragOut };
    follow.current = () => {
      const drag = ride.current;
      if (!strip || !drag) return;
      const chip = chipAt(strip, live.current.ids, drag.id);
      if (!chip) return;
      const box = chip.getBoundingClientRect();
      const bounds = strip.getBoundingClientRect();
      const offset = followOffset(
        drag.pointerX,
        drag.grab,
        box.left - translateOf(chip),
        box.width,
        bounds.left,
        bounds.right,
      );
      setChipTranslate(chip, `${offset}px 0`);
    };
  });
  // A move re-lays the strip: the chips the dragged one passed slide from their old slots to their
  // new ones, and the dragged one stays under the pointer.
  const order = ids.join("\u0000");
  useLayoutEffect(() => {
    const was = before.current;
    before.current = undefined;
    if (!strip || !was) return;
    const chips = chipsById(strip, live.current.ids);
    if (!reducedMotion())
      for (const { id, delta } of slides(was, slotLefts(chips), ride.current?.id)) {
        const chip = chips.get(id);
        if (chip) slide(chip, delta);
      }
    follow.current();
  }, [order, strip]);
  useEffect(() => {
    if (!strip) return;
    /// `moved`: past the slop (a drag, not a click); `dragged`: the chip lifted to reorder.
    let press:
      | {
          id: string;
          x: number;
          y: number;
          pointer: number;
          moved: boolean;
          dragged: boolean;
          rtl: boolean;
          bounds: { top: number; bottom: number; left: number; right: number } | undefined;
        }
      | undefined;
    let dragFrame = 0;
    const cancelDragFrame = () => {
      if (dragFrame) {
        cancelAnimationFrame(dragFrame);
        dragFrame = 0;
      }
    };
    const canReorder = () => Boolean(live.current.onReorder) && live.current.ids.length > 1;
    const slotOf = (target: EventTarget | null) =>
      target instanceof Element ? (target.closest(SLOT) as HTMLElement | null) : null;
    const idOf = (slot: HTMLElement | null) =>
      slot ? live.current.ids[Number(slot.dataset.attachmentIndex)] : undefined;
    // FastDOM read-then-write pass for a coalesced drag frame: measures strip bounds and every slot
    // once, reuses those slot lefts for FLIP slides on reorder, and writes the dragged chip translate
    // without triggering a second DOM walk or style read.
    const applyDragMove = () => {
      dragFrame = 0;
      const active = press;
      const drag = ride.current;
      if (!active || !active.dragged || !drag) return;
      if (isPageHidden(strip.ownerDocument)) return end();
      const { ids: order, onReorder: reorder } = live.current;
      const bounds = strip.getBoundingClientRect();
      active.bounds = bounds;
      const otherCenters: number[] = [];
      let draggedChip: HTMLElement | undefined;
      let draggedSlotLeft = 0;
      let draggedWidth = 0;
      let measuredLefts: Map<string, number> | undefined;
      for (const slot of strip.querySelectorAll<HTMLElement>(SLOT)) {
        const id = idOf(slot);
        if (id === undefined) continue;
        const chip = chipOf(slot);
        const box = chip.getBoundingClientRect();
        const slotLeft = box.left - translateOf(chip);
        if (!measuredLefts) measuredLefts = new Map<string, number>();
        measuredLefts.set(id, slotLeft);
        if (id === active.id) {
          draggedChip = chip;
          draggedSlotLeft = slotLeft;
          draggedWidth = box.width;
        } else {
          otherCenters.push(slotLeft + box.width / 2);
        }
      }
      const index = dropIndex(drag.pointerX, otherCenters, active.rtl);
      if (order.indexOf(active.id) !== index && reorder) {
        // Where every chip sits before the move, so the re-laid strip slides them from there.
        before.current = measuredLefts;
        reorder(active.id, index);
      }
      if (draggedChip) {
        const offset = followOffset(drag.pointerX, drag.grab, draggedSlotLeft, draggedWidth, bounds.left, bounds.right);
        setChipTranslate(draggedChip, `${offset}px 0`);
      }
    };
    const scheduleDragMove = () => {
      if (typeof requestAnimationFrame !== "function") {
        applyDragMove();
        return;
      }
      if (!dragFrame) dragFrame = requestAnimationFrame(applyDragMove);
    };
    // Release: the dragged chip glides from under the pointer into its slot.
    const settle = (id: string) => {
      ride.current = undefined;
      const chip = chipAt(strip, live.current.ids, id);
      if (!chip) return;
      const offset = Number.parseFloat(chip.style.translate) || 0;
      setChipTranslate(chip, "");
      if (offset && !reducedMotion() && !isPageHidden(strip.ownerDocument)) slide(chip, offset);
    };
    const down = (event: PointerEvent) => {
      if (event.button !== 0 || (!canReorder() && !live.current.onDragOut)) return;
      // A chip's content opened in place (ContentChip.tsx's panel: a pick's report) is for reading:
      // a press there selects its text and never picks the chip up.
      if (event.target instanceof Element && event.target.closest(OPENED_CONTENT)) return;
      const id = idOf(slotOf(event.target));
      if (!id) return;
      detachPress();
      press = {
        id,
        x: event.clientX,
        y: event.clientY,
        pointer: event.pointerId,
        moved: false,
        dragged: false,
        rtl: false,
        bounds: undefined,
      };
      attachPress();
    };
    const move = (event: PointerEvent) => {
      if (!press || event.pointerId !== press.pointer) return;
      // Released where the strip never heard it, or the page hid mid-drag: the press is over.
      if (event.buttons === 0 || isPageHidden(strip.ownerDocument)) return end();
      const view = strip.ownerDocument.defaultView;
      const out = live.current.onDragOut;
      if (
        out &&
        press.moved &&
        tornOff(
          event.clientX,
          event.clientY,
          press.bounds ?? (press.bounds = strip.getBoundingClientRect()),
          view?.innerWidth ?? Infinity,
          view?.innerHeight ?? Infinity,
        ) &&
        out(press.id)
      ) {
        event.preventDefault();
        return end();
      }
      if (!press.moved) {
        if (Math.hypot(event.clientX - press.x, event.clientY - press.y) < DRAG_SLOP_PX) return;
        press.moved = true;
        press.bounds = strip.getBoundingClientRect();
        trySetPointerCapture(strip, event.pointerId);
      }
      event.preventDefault();
      // One chip, or a strip that does not reorder: the press only waits to leave the strip.
      if (!canReorder()) return;
      if (!press.dragged) {
        press.dragged = true;
        press.rtl = getComputedStyle(strip).direction === "rtl";
        const chip = chipAt(strip, live.current.ids, press.id);
        // A slide or settle still running on it stops: the chip is picked up where its slot is.
        if (chip) finishSlides(chip);
        const left = chip ? chip.getBoundingClientRect().left : press.x;
        ride.current = { id: press.id, pointerX: event.clientX, grab: press.x - left };
        setDragging(press.id);
      }
      const drag = ride.current;
      if (drag) drag.pointerX = event.clientX;
      scheduleDragMove();
    };
    const end = () => {
      cancelDragFrame();
      detachPress();
      if (press?.dragged) {
        settle(press.id);
        setDragging(undefined);
      }
      press = undefined;
    };
    const up = (event: PointerEvent) => {
      if (!press || event.pointerId !== press.pointer) return;
      if (event.type === "pointerup" && dragFrame && press.dragged) {
        cancelDragFrame();
        if (ride.current) ride.current.pointerX = event.clientX;
        applyDragMove();
      } else {
        cancelDragFrame();
      }
      detachPress();
      if (press.moved) {
        // The press was a drag: the click it ends with opens nothing and removes nothing.
        const swallow = (click: MouseEvent) => {
          click.stopPropagation();
          click.preventDefault();
        };
        strip.addEventListener("click", swallow, { capture: true, once: true });
        setTimeout(() => strip.removeEventListener("click", swallow, { capture: true }), 0);
      }
      if (press.dragged) {
        settle(press.id);
        setDragging(undefined);
      }
      press = undefined;
    };
    const key = (event: KeyboardEvent) => {
      if (
        !event.altKey ||
        event.metaKey ||
        event.ctrlKey ||
        event.shiftKey ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        (event.key !== "ArrowLeft" && event.key !== "ArrowRight")
      )
        return;
      const id = idOf(slotOf(event.target));
      const { ids: order, onReorder: reorder } = live.current;
      if (!id || !reorder) return;
      event.preventDefault();
      // The arrow's way on screen: right to left, Option-Left moves a chip later in the strip.
      const earlier = (event.key === "ArrowLeft") !== (getComputedStyle(strip).direction === "rtl");
      const index = order.indexOf(id) + (earlier ? -1 : 1);
      if (index < 0 || index >= order.length) return;
      before.current = slotLefts(chipsById(strip, order));
      reorder(id, index);
    };
    // A press that ends outside the strip, or a window that loses focus mid-press, ends it too.
    // Attached only while a press is active so idle mounted strips hold zero pointermove/window listeners.
    const view = strip.ownerDocument.defaultView;
    let pressAttached = false;
    let stopPressVisibility: (() => void) | undefined;
    const away = (event: PointerEvent) => {
      if (press && event.pointerId === press.pointer && !strip.contains(event.target as Node)) end();
    };
    const attachPress = () => {
      if (pressAttached) return;
      pressAttached = true;
      stopPressVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) end();
      }, strip.ownerDocument);
      strip.addEventListener("pointermove", move);
      strip.addEventListener("pointerup", up);
      strip.addEventListener("pointercancel", up);
      view?.addEventListener("pointerup", away, true);
      view?.addEventListener("pointercancel", away, true);
      view?.addEventListener("blur", end);
    };
    const detachPress = () => {
      if (!pressAttached) return;
      pressAttached = false;
      stopPressVisibility?.();
      stopPressVisibility = undefined;
      strip.removeEventListener("pointermove", move);
      strip.removeEventListener("pointerup", up);
      strip.removeEventListener("pointercancel", up);
      view?.removeEventListener("pointerup", away, true);
      view?.removeEventListener("pointercancel", away, true);
      view?.removeEventListener("blur", end);
    };
    strip.addEventListener("pointerdown", down);
    strip.addEventListener("keydown", key);
    return () => {
      cancelDragFrame();
      detachPress();
      strip.removeEventListener("pointerdown", down);
      strip.removeEventListener("keydown", key);
    };
  }, [strip]);
  return { ref: setStrip, dragging };
}

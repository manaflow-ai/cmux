"use client";

import {
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent as ReactMouseEvent,
  type PointerEvent as ReactPointerEvent,
  type RefObject,
} from "react";
import { flushSync } from "react-dom";

/**
 * A held row drag, laid out like the app's in-place reorder (CmuxNextSidebar
 * SidebarListView+InPlaceReorder): the list order never changes while the
 * row is held. Every row's slot is measured once at the lift, the lifted
 * card follows the pointer, and the other rows spring out of the way of the
 * slot under it. On release the card settles into that slot and only then
 * does the list take the new order.
 */
type RowDrag = {
  id: string;
  pointerId: number;
  el: HTMLElement;
  rows: HTMLElement[];
  /** Index of the dragged row in `rows`. */
  from: number;
  /** Each row's top at the lift, in the list's own (unscaled) px. */
  tops: number[];
  /** The step between two rows: a row's height plus the list gap. */
  pitch: number;
  startY: number;
  /** Screen px per list px: the demo window is scaled to fit. */
  scale: number;
  /** The card's offset from its own slot, in list px. */
  ty: number;
  /** The slot the card would drop into now. */
  slot: number;
  moved: boolean;
  /** The landing's fallback timer, when the card is settling. */
  landing?: number;
};

const DRAG_THRESHOLD_PX = 4;
// The app's drag spring (MotionSpring.move) as a CSS curve: quick, settles
// without a bounce. A retarget mid-flight starts from what is on screen.
const SPRING = "transform 260ms cubic-bezier(0.2, 0.9, 0.25, 1)";
const LAND_MS = 260;

/**
 * The trackpad tick the app plays when the drop slot changes
 * (DragReorderHaptics): one tap per new slot, none at the lift or the drop.
 * Browsers cannot drive a Mac trackpad's actuator, so this taps where the
 * Vibration API exists (Android phones) and the springing rows carry it
 * everywhere else.
 */
function tick() {
  if (typeof navigator !== "undefined" && "vibrate" in navigator) navigator.vibrate?.(8);
}

/** The slot whose top is nearest the card's top: changes as it passes a row's middle. */
function slotFor(tops: number[], cardTop: number) {
  let best = 0;
  for (let k = 1; k < tops.length; k++) {
    if (Math.abs(tops[k] - cardTop) < Math.abs(tops[best] - cardTop)) best = k;
  }
  return best;
}

/** Makes room for the card: the rows between its home and its slot shift one row toward its home. */
function layoutRows(d: RowDrag) {
  d.rows.forEach((row, k) => {
    if (k === d.from) return;
    let shift = 0;
    if (d.from < d.slot && k > d.from && k <= d.slot) shift = -d.pitch;
    if (d.slot < d.from && k >= d.slot && k < d.from) shift = d.pitch;
    row.style.transition = SPRING;
    row.style.transform = shift ? `translateY(${shift}px)` : "";
  });
}

function clearRows(d: RowDrag) {
  for (const row of d.rows) {
    row.style.transition = "";
    row.style.transform = "";
  }
}

/**
 * Drag a sidebar workspace row to reorder it, like the app: the row lifts
 * (a shadow, no scale) and follows the pointer up and down, the others
 * spring out of the way as it passes their middle, each new slot ticks, and
 * on release it settles into place.
 */
export function useSidebarReorder(
  listRef: RefObject<HTMLElement | null>,
  onReorder: ((id: string, beforeId: string | null) => void) | undefined,
) {
  const [draggingId, setDraggingId] = useState<string | null>(null);
  const drag = useRef<RowDrag | null>(null);
  const suppressClick = useRef(false);

  const lift = (d: RowDrag) => {
    const list = listRef.current;
    if (!list) return false;
    const rows = Array.from(list.querySelectorAll<HTMLElement>("[data-ws-row]"));
    const from = rows.indexOf(d.el);
    if (from < 0 || rows.length < 2) return false;
    const listTop = list.getBoundingClientRect().top;
    d.rows = rows;
    d.from = from;
    d.slot = from;
    d.tops = rows.map((row) => (row.getBoundingClientRect().top - listTop) / d.scale);
    d.pitch = from + 1 < rows.length ? d.tops[from + 1] - d.tops[from] : d.tops[from] - d.tops[from - 1];
    d.moved = true;
    d.el.style.transition = "";
    setDraggingId(d.id);
    return true;
  };

  const onPointerDown = (id: string) => (e: ReactPointerEvent<HTMLElement>) => {
    if (!onReorder || e.button !== 0 || drag.current) return;
    // A finger on a row scrolls the list (touch-action: pan-y); reordering is for a mouse or pen.
    if (e.pointerType === "touch") return;
    const el = e.currentTarget;
    drag.current = {
      id,
      pointerId: e.pointerId,
      el,
      rows: [],
      from: 0,
      tops: [],
      pitch: 0,
      startY: e.clientY,
      scale: el.getBoundingClientRect().height / (el.offsetHeight || 1) || 1,
      ty: 0,
      slot: 0,
      moved: false,
    };
    // Hold the pointer from the press, so a release anywhere ends this drag.
    el.setPointerCapture(e.pointerId);
  };

  const onPointerMove = (e: ReactPointerEvent<HTMLElement>) => {
    const d = drag.current;
    if (!d || d.landing !== undefined || e.pointerId !== d.pointerId) return;
    if (!d.moved) {
      if (Math.abs(e.clientY - d.startY) < DRAG_THRESHOLD_PX) return;
      if (!lift(d)) {
        drag.current = null;
        return;
      }
    }
    // Follow the pointer on one axis, kept half inside the list's rows.
    const first = d.tops[0];
    const last = d.tops[d.tops.length - 1];
    const home = d.tops[d.from];
    const raw = (e.clientY - d.startY) / d.scale;
    d.ty = Math.min(Math.max(raw, first - home - d.pitch / 2), last - home + d.pitch / 2);
    d.el.style.transform = `translateY(${d.ty}px)`;

    const slot = slotFor(d.tops, home + d.ty);
    if (slot !== d.slot) {
      d.slot = slot;
      layoutRows(d);
      tick();
    }
  };

  /** Settles the card into its slot, then gives the list the new order. */
  const land = (commit: boolean) => {
    const d = drag.current;
    if (!d || d.landing !== undefined) return;
    if (!d.moved) {
      drag.current = null;
      return;
    }
    suppressClick.current = true;
    if (!commit) {
      d.slot = d.from;
      layoutRows(d);
    }
    const target = d.tops[d.slot] - d.tops[d.from];
    d.el.style.transition = SPRING;
    d.el.style.transform = `translateY(${target}px)`;
    // The shadow drops as it lands, like the app's card.
    setDraggingId(null);

    const finish = () => {
      d.el.removeEventListener("transitionend", onEnd);
      window.clearTimeout(d.landing);
      const order = d.rows.map((row) => row.dataset.wsRow ?? "");
      const ids = order.filter((_, k) => k !== d.from);
      const beforeId = ids[d.slot] ?? null;
      const changed = d.slot !== d.from;
      // Commit the order and drop the offsets in one frame, so nothing jumps.
      flushSync(() => {
        if (changed) onReorder?.(d.id, beforeId);
      });
      clearRows(d);
      drag.current = null;
    };
    const onEnd = (event: TransitionEvent) => {
      if (event.target === d.el && event.propertyName === "transform") finish();
    };
    d.el.addEventListener("transitionend", onEnd);
    d.landing = window.setTimeout(finish, LAND_MS + 80);
  };

  const onKeyDown = (e: ReactKeyboardEvent<HTMLElement>) => {
    if (e.key === "Escape" && drag.current?.moved) land(false);
  };

  // The click that ends a drag should not also open the workspace.
  const onClickCapture = (e: ReactMouseEvent) => {
    if (!suppressClick.current) return;
    suppressClick.current = false;
    e.preventDefault();
    e.stopPropagation();
  };

  return {
    draggingId,
    rowProps: (id: string) => ({
      "data-ws-row": id,
      onPointerDown: onPointerDown(id),
      onPointerMove,
      onPointerUp: () => land(true),
      onPointerCancel: () => land(false),
      onKeyDown,
      onClickCapture,
    }),
  };
}

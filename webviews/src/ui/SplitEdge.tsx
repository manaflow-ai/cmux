// The draggable edge between two side-by-side panes of a webview: the side preview panel beside the
// chat, a list beside its detail. A line between two panes reads as a split divider, so it drags like
// one (Leo, 2026-11-09: "there's this supposed divider-looking thing that I can't actually drag, and
// it just looks super awkward"). It draws as a native split divider does (CmuxNextLayout
// DividerHandleView): the pane's own hairline at rest, a 2px line in the focus ring's color at 60% while
// hovered or dragged, and a hit zone wider than the line, centred on it. A double-click puts the pane
// back to its default width.
//
// The edge sizes its parent, the pane it sits on: it writes the width to a CSS custom property, which
// the surface's CSS reads (`flex-basis: var(--x, default)`, a grid track), on the parent or on a
// container every element that moves with the pane reads it from. A drag writes at most once a frame
// and never re-renders React; the width is saved when the drag ends and read again on mount. `min` and
// `max` bound the drag; the surface's CSS still clamps what it reads, so a width saved in a wide pane
// never crowds a narrow one.
import { useLayoutEffect, useRef } from "react";
import { declareMove } from "../layout/motionContract";
import { RESIZE_HANDLE_PROPS } from "../scrollers";
import "./SplitEdge.css";
import { watchPress } from "./pressRelease";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/** How long a one-off split resize (a pane opening or closing beside another, a double-click reset) is
 *  declared: the frames that lay it out and the judge's read of them, with room for slow frames. Ending
 *  it two frames later was too early: a busy page's judge read the laid-out frame after it ended. */
const SPLIT_RESIZE_MS = 300;

/**
 * Declares the resize a split makes when a pane opens or closes beside another, or its width is put
 * back (schemas/layout-motion/contract.json `resize`): every box moves once, to its new place. `once`
 * keeps it honest: a second move of a box in the window (a bounce) stays undeclared.
 */
export function declareSplitResize(by: string): void {
  declareMove({ event: "resize", scope: "all", once: true, by }, { ms: SPLIT_RESIZE_MS });
}

/**
 * For a pane that opens beside another and narrows it (a side panel beside the chat): declares the
 * split's resize before the frame that lays the opening out, and again for the closing. Each box moves
 * once, to its new place, in that frame; a second move (a row rewrapped a frame later) is a bounce and
 * stays undeclared. `undefined`: the pane opens in a place of its own (a tab), beside nothing it
 * narrows, so there is no resize to declare.
 */
export function useSplitOpenResize(pane: string | undefined): void {
  useLayoutEffect(() => {
    if (pane === undefined) return;
    declareSplitResize(`${pane} opens`);
    return () => declareSplitResize(`${pane} closes`);
  }, [pane]);
}

export type SplitEdgeProps = {
  /** Which side of the sized pane the edge is on: `left` for a panel on the right of what it splits;
   * `start` and `end` follow the writing direction, for a pane whose border does. */
  side: "left" | "right" | "start" | "end";
  /** The custom property the surface's CSS reads the width from. */
  property: `--${string}`;
  /** Where the width is saved (localStorage). */
  storageKey: string;
  /** `px`, or `vw`: a share of the page's width, kept as a native split keeps its ratio. */
  unit?: "px" | "vw";
  /** Drag bounds, in `unit`. */
  min: number;
  max: number;
  /** The element that carries the property: the sized pane (default) or its parent. */
  on?: "pane" | "parent";
};

const readStored = (key: string): number | undefined => {
  try {
    const value = Number(globalThis.localStorage?.getItem(key));
    return Number.isFinite(value) && value > 0 ? value : undefined;
  } catch {
    return undefined;
  }
};
const writeStored = (key: string, value: number | undefined) => {
  try {
    const store = globalThis.localStorage;
    const raw = value === undefined ? null : String(value);
    if (!store || store.getItem(key) === raw) return;
    if (raw === null) store.removeItem(key);
    else store.setItem(key, raw);
  } catch {
    // A page without storage keeps the width until it unloads.
  }
};

/** The width a drag to `clientX` gives a pane spanning `left`..`right`, in `unit`, within bounds. */
function setSplitResizing(pane: HTMLElement | null | undefined, active: boolean): void {
  if (!pane) return;
  if (active) pane.dataset.splitResizing = "";
  else delete pane.dataset.splitResizing;
}

export function splitEdgeWidth(
  side: "left" | "right",
  clientX: number,
  pane: { left: number; right: number },
  unit: NonNullable<SplitEdgeProps["unit"]>,
  pageWidth: number,
  min: number,
  max: number,
): number {
  const px = side === "left" ? pane.right - clientX : clientX - pane.left;
  const value = unit === "vw" ? (pageWidth > 0 ? (px / pageWidth) * 100 : min) : px;
  return Math.round(Math.min(max, Math.max(min, value)) * 10) / 10;
}

export function SplitEdge({ side, property, storageKey, unit = "px", min, max, on = "pane" }: SplitEdgeProps) {
  const handle = useRef<HTMLDivElement>(null);
  const drag = useRef<
    | {
        pane: DOMRect;
        side: "left" | "right";
        value: number;
        frame: number;
        pendingApply: boolean;
        moved: boolean;
        doc: Document;
        /** Ends the drag's resize declaration (`split edge drag`). */
        undeclare: () => void;
        stopVisibility: () => void;
      }
    | undefined
  >(undefined);
  // The drag's press (pressRelease.ts): it ends the drag also where the page never hears the release.
  const stopPress = useRef<() => void>(undefined);
  const configRef = useRef({ min, max, on, unit });
  useLayoutEffect(() => {
    configRef.current = { min, max, on, unit };
  });
  const target = () => {
    const pane = handle.current?.parentElement ?? undefined;
    return on === "parent" ? (pane?.parentElement ?? undefined) : pane;
  };
  const apply = (value: number | undefined) => {
    const element = target();
    if (!element) return;
    if (value === undefined) element.style.removeProperty(property);
    else element.style.setProperty(property, `${value}${unit}`);
  };
  // Before the first paint, so a saved width never shows the default for a frame first. The parent
  // outlives the edge, so the property leaves with it.
  useLayoutEffect(() => {
    const cfg = configRef.current;
    const pane = handle.current?.parentElement ?? undefined;
    const element = cfg.on === "parent" ? (pane?.parentElement ?? undefined) : pane;
    const stored = readStored(storageKey);
    if (stored !== undefined && element) {
      element.style.setProperty(property, `${Math.min(cfg.max, Math.max(cfg.min, stored))}${cfg.unit}`);
    }
    return () => {
      // A pane that leaves mid-drag gets no pointerup: its markers leave with it.
      stopPress.current?.();
      stopPress.current = undefined;
      if (drag.current) {
        drag.current.stopVisibility();
        if (drag.current.frame) cancelAnimationFrame(drag.current.frame);
        drag.current.undeclare();
        drag.current = undefined;
        delete document.documentElement.dataset.splitResizing;
      }
      element?.style.removeProperty(property);
    };
  }, [storageKey, property]);
  const scheduleApply = (state: NonNullable<typeof drag.current>) => {
    if (isPageHidden(state.doc)) {
      state.pendingApply = true;
      return;
    }
    if (!state.frame) {
      state.frame = requestAnimationFrame(() => {
        state.frame = 0;
        if (drag.current !== state) return;
        if (isPageHidden(state.doc)) {
          state.pendingApply = true;
          return;
        }
        state.pendingApply = false;
        apply(state.value);
      });
    }
  };
  const end = () => {
    stopPress.current = undefined;
    const state = drag.current;
    if (!state) return;
    state.stopVisibility();
    if (state.frame) cancelAnimationFrame(state.frame);
    state.frame = 0;
    state.pendingApply = false;
    state.undeclare();
    // A press that never moved (half of a double-click) changes and saves nothing.
    if (state.moved) {
      // The release's own write moves each box once more.
      declareSplitResize("split edge release");
      apply(state.value);
      writeStored(storageKey, state.value);
    }
    drag.current = undefined;
    setSplitResizing(handle.current?.parentElement, false);
    delete document.documentElement.dataset.splitResizing;
  };
  const reset = () => {
    const state = drag.current;
    const element = target();
    // A browser can deliver the click that completes a double-click before the synthetic
    // `dblclick`, and a lost pointer release can leave the press watcher active. Clear every
    // pending write and marker before restoring the default so an old drag cannot put the
    // custom width back after the reset.
    stopPress.current?.();
    stopPress.current = undefined;
    if (state) {
      cancelAnimationFrame(state.frame);
      state.undeclare();
      drag.current = undefined;
      delete handle.current?.parentElement?.dataset.splitResizing;
      delete document.documentElement.dataset.splitResizing;
    }
    // The click and dblclick events for one gesture can both arrive. Once the width is already
    // at its default, the second event has no move to declare and is intentionally a no-op.
    const hasWidth = !!element?.style.getPropertyValue(property) || readStored(storageKey) !== undefined;
    if (!state && !hasWidth) return;
    declareSplitResize("split edge reset");
    apply(undefined);
    writeStored(storageKey, undefined);
  };
  return (
    <div
      ref={handle}
      className="ui-split-edge"
      {...RESIZE_HANDLE_PROPS}
      data-side={side}
      // A pointer affordance, as a native split divider and Session Info's edge are; the panes keep
      // their own keyboard paths.
      aria-hidden="true"
      onPointerDown={(event) => {
        const pane = handle.current?.parentElement;
        if (event.button !== 0 || !pane) return;
        event.preventDefault();
        event.currentTarget.setPointerCapture?.(event.pointerId);
        const rect = pane.getBoundingClientRect();
        const rtl = getComputedStyle(pane).direction === "rtl";
        const physical = side === "start" ? (rtl ? "right" : "left") : side === "end" ? (rtl ? "left" : "right") : side;
        // Every box beside the edge moves on every frame of the drag: the split's resize, declared
        // while it runs (schemas/layout-motion/contract.json `resize`, #46599).
        const doc = event.currentTarget.ownerDocument;
        const undeclare = declareMove({ event: "resize", scope: "all", by: "split edge drag" });
        const nextDrag: NonNullable<typeof drag.current> = {
          pane: rect,
          side: physical,
          value: 0,
          frame: 0,
          pendingApply: false,
          moved: false,
          doc,
          undeclare,
          stopVisibility: () => {},
        };
        if (typeof doc.addEventListener === "function") {
          nextDrag.stopVisibility = onPageVisibilityChange((hidden) => {
            if (drag.current !== nextDrag) return;
            if (hidden) {
              if (nextDrag.frame) {
                cancelAnimationFrame(nextDrag.frame);
                nextDrag.frame = 0;
                nextDrag.pendingApply = true;
              }
            } else if (nextDrag.pendingApply && nextDrag.moved) {
              nextDrag.pendingApply = false;
              scheduleApply(nextDrag);
            }
          }, doc);
        }
        drag.current = nextDrag;
        setSplitResizing(pane, true);
        // The page's too: the resize cursor holds over the other pane and its frames while dragging.
        document.documentElement.dataset.splitResizing = "";
        // Its pointerup, pointercancel or lost capture, and also the window's blur or a move with no
        // button down (released over another window, where the page hears nothing).
        stopPress.current?.();
        stopPress.current = watchPress(doc, { pointerId: event.pointerId, end });
      }}
      onPointerMove={(event) => {
        const state = drag.current;
        if (!state) return;
        state.value = splitEdgeWidth(state.side, event.clientX, state.pane, unit, window.innerWidth, min, max);
        state.moved = true;
        // One write a frame, however many moves the pointer sends.
        scheduleApply(state);
      }}
      // `click.detail` keeps every second click in a rapid click run equalizing, including the
      // fourth click after two consecutive double-clicks. Some WebKit paths omit `dblclick` when
      // the pointer press is captured, so the detail path is the reliable event boundary.
      onClick={(event) => {
        if (event.detail >= 2 && event.detail % 2 === 0) reset();
      }}
      onDoubleClick={reset}
    />
  );
}

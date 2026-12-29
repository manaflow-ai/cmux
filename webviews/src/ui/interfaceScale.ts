// The Text Size (interface scale) a floating surface's geometry follows (Leo, 2026-11-12: "evidently
// you zoom in and it doesn't really, you know, it doesn't follow"). Cmd +/- is a page zoom, so px
// follow it already; Text Size and density are not: the App writes `--cmux-interface-scale` on <html>
// (DesignSettings.interfaceScaleScript) and dispatches `cmux-ui-scale-change`. Text sized by the type
// tokens grows with it, so a popover, card or chip placed with a px literal clips its own label.
//
// CSS uses `--ui-px` (ui/popupSurface.css): one px at the interface scale, `calc(320 * var(--ui-px, 1px))`.
// JS geometry (a width a clamp reckons with, the height that picks a side) uses `scaledPx` here, read
// when it places, and `onInterfaceScaleChange` to place again when the scale changes while open.
// The tooltip's gap (tooltipTokens.ts) reads the same value.

import { observeRootAttributes } from "./rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/** The event the App dispatches on the page's window after it writes new scale tokens. */
export const INTERFACE_SCALE_EVENT = "cmux-ui-scale-change";
const INTERFACE_SCALE_VAR = "--cmux-interface-scale";
const SCALE_ROOT_ATTRIBUTES = ["style", "class"] as const;

type ScaleHub = {
  listeners: Set<() => void>;
  detach: () => void;
};
const scaleHubs = new WeakMap<Window, ScaleHub>();
const NOOP = () => {};

type ComputedScaleEntry = {
  getComputedStyle: Window["getComputedStyle"];
  value: string;
  stop: () => void;
};
const computedScales = new WeakMap<Element, ComputedScaleEntry>();

function computedScale(win: Window, root: Element): string {
  const doc = root.ownerDocument;
  if (
    !doc ||
    root !== doc.documentElement ||
    typeof MutationObserver !== "function" ||
    typeof Node === "undefined" ||
    !(root instanceof Node)
  ) {
    return win.getComputedStyle(root).getPropertyValue(INTERFACE_SCALE_VAR);
  }
  const cached = computedScales.get(root);
  if (cached && cached.getComputedStyle === win.getComputedStyle) return cached.value;
  cached?.stop();
  const value = win.getComputedStyle(root).getPropertyValue(INTERFACE_SCALE_VAR);
  let active = true;
  const entry: ComputedScaleEntry = {
    getComputedStyle: win.getComputedStyle,
    value,
    stop: () => {},
  };
  const forget = () => {
    if (!active) return;
    active = false;
    if (computedScales.get(root) === entry) computedScales.delete(root);
    stopWatch();
    stopEvent();
  };
  const stopWatch = observeRootAttributes(doc, SCALE_ROOT_ATTRIBUTES, forget);
  const stopEvent = onInterfaceScaleChange(forget, win);
  entry.stop = forget;
  computedScales.set(root, entry);
  return value;
}

/** The page's interface scale (Text Size over the default), 1 with none to read. */
export function interfaceScale(view?: Window | null, root?: Element | null): number {
  const win = view === undefined ? (typeof window === "undefined" ? null : window) : view;
  const targetRoot = root ?? win?.document?.documentElement;
  if (!targetRoot) return 1;
  // The App writes `--cmux-interface-scale` inline on <html> (DesignSettings.interfaceScaleScript),
  // so reading inline style avoids forcing a full getComputedStyle recalc on hot layout frames.
  const inline = (targetRoot as Partial<HTMLElement>).style?.getPropertyValue?.(INTERFACE_SCALE_VAR);
  if (inline && inline.trim()) {
    const parsed = Number.parseFloat(inline);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 1;
  }
  const readComputed =
    win && typeof win.getComputedStyle === "function"
      ? win.getComputedStyle
      : view === undefined && typeof globalThis.getComputedStyle === "function"
        ? globalThis.getComputedStyle
        : undefined;
  if (!readComputed) return 1;
  const value = Number.parseFloat(
    win && readComputed === win.getComputedStyle
      ? computedScale(win, targetRoot)
      : readComputed(targetRoot).getPropertyValue(INTERFACE_SCALE_VAR),
  );
  return Number.isFinite(value) && value > 0 ? value : 1;
}

/** `px` at the interface scale of `view` (the page's window by default), CSS px. */
export function scaledPx(px: number, view?: Window | null): number {
  return px * interfaceScale(view);
}

/** The window an element's geometry is read in, if it has one. */
export function viewOf(node: { ownerDocument?: Document | null } | null | undefined): Window | null {
  return node?.ownerDocument?.defaultView ?? null;
}

/** Calls `listener` each time the App changes the scale tokens on `view`; returns the unsubscribe. */
export function onInterfaceScaleChange(listener: () => void, view?: Window | null): () => void {
  const win = view === undefined ? (typeof window === "undefined" ? null : window) : view;
  if (!win) return NOOP;
  let hub = scaleHubs.get(win);
  if (!hub) {
    const listeners = new Set<() => void>();
    const doc = win.document ?? undefined;
    let listening = false;
    let hiddenScale: number | undefined;
    const invoke = (fn: () => void) => {
      try {
        fn();
      } catch (error) {
        console.error("[interfaceScale] scale change listener failed:", error);
      }
    };
    const dispatch = () => {
      const size = listeners.size;
      if (size === 0) return;
      if (size === 1) {
        invoke(listeners.values().next().value!);
        return;
      }
      for (const fn of Array.from(listeners)) {
        if (!listeners.has(fn)) continue;
        invoke(fn);
      }
    };
    const attach = () => {
      if (listening) return;
      listening = true;
      win.addEventListener(INTERFACE_SCALE_EVENT, dispatch);
    };
    const detachListener = () => {
      if (!listening) return;
      listening = false;
      win.removeEventListener(INTERFACE_SCALE_EVENT, dispatch);
    };
    let stopVisibility: () => void = NOOP;
    hub = {
      listeners,
      detach: () => {
        stopVisibility();
        detachListener();
      },
    };
    scaleHubs.set(win, hub);
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detachListener();
        hiddenScale = interfaceScale(win);
      } else {
        attach();
        const prev = hiddenScale;
        hiddenScale = undefined;
        if (prev !== undefined && interfaceScale(win) !== prev) dispatch();
      }
    }, doc);
    if (isPageHidden(doc)) hiddenScale = interfaceScale(win);
    else attach();
  }
  const current = hub;
  current.listeners.add(listener);
  let active = true;
  return () => {
    if (!active) return;
    active = false;
    current.listeners.delete(listener);
    if (current.listeners.size === 0 && scaleHubs.get(win) === current) {
      scaleHubs.delete(win);
      current.detach();
    }
  };
}

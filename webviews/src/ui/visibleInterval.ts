// Visibility-aware interval helper that pauses periodic polling/clock timers whenever the page is
// hidden (`document.hidden` or `<html data-cmux-page-hidden>`), eliminating background wakeups in
// parked tabs and catching up immediately when the page becomes visible again.
import { observeRootAttributes } from "./rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "./spinnerClock";

/** Whether `doc` is currently hidden via Page Visibility or the app's parked-tab attribute. */
export function isPageHidden(
  doc: Document | null | undefined = typeof document === "undefined" ? undefined : document,
): boolean {
  if (!doc) return false;
  if (
    typeof doc.documentElement?.hasAttribute === "function" &&
    doc.documentElement.hasAttribute(PAGE_HIDDEN_ATTRIBUTE)
  )
    return true;
  if (doc.visibilityState === "hidden") return true;
  if (Object.prototype.hasOwnProperty.call(doc, "hidden")) return Boolean(doc.hidden);
  return false;
}

type VisibilityHub = {
  listeners: Set<(hidden: boolean) => void>;
  snapshot: ((hidden: boolean) => void)[] | null;
  hidden: boolean;
  stop: () => void;
};

const PAGE_HIDDEN_ATTRS = [PAGE_HIDDEN_ATTRIBUTE] as const;
const hubs = new WeakMap<Document, VisibilityHub>();
const NOOP = () => {};

/**
 * Calls `listener(hidden)` whenever `isPageHidden(doc)` flips, sharing one `visibilitychange`
 * listener and the shared per-document root `MutationObserver` (`observeRootAttributes`).
 */
export function onPageVisibilityChange(
  listener: (hidden: boolean) => void,
  doc: Document | null | undefined = typeof document === "undefined" ? undefined : document,
): () => void {
  if (!doc) return NOOP;
  let hub = hubs.get(doc);
  if (!hub) {
    const listeners = new Set<(hidden: boolean) => void>();
    const current: VisibilityHub = {
      listeners,
      snapshot: null,
      hidden: isPageHidden(doc),
      stop: () => {},
    };
    const sync = () => {
      const next = isPageHidden(doc);
      if (next === current.hidden) return;
      current.hidden = next;
      const size = listeners.size;
      if (size === 1) {
        listeners.values().next().value!(next);
      } else if (size > 1) {
        let snapshot = current.snapshot;
        if (snapshot === null) {
          snapshot = [...listeners];
          current.snapshot = snapshot;
        }
        for (let i = 0; i < snapshot.length; i += 1) {
          const fn = snapshot[i]!;
          if (listeners.has(fn)) fn(next);
        }
      }
    };
    const stopRoot = observeRootAttributes(doc, PAGE_HIDDEN_ATTRS, sync);
    doc.addEventListener("visibilitychange", sync);
    current.stop = () => {
      stopRoot();
      doc.removeEventListener("visibilitychange", sync);
    };
    hub = current;
    hubs.set(doc, hub);
  }
  const current = hub;
  current.listeners.add(listener);
  current.snapshot = null;
  let active = true;
  return () => {
    if (!active) return;
    active = false;
    if (current.listeners.delete(listener)) current.snapshot = null;
    if (current.listeners.size === 0) {
      current.stop();
      if (hubs.get(doc) === current) hubs.delete(doc);
    }
  };
}

export type VisibleIntervalOptions = {
  /** Run `tick` immediately on start (when visible). Default `false`. */
  immediate?: boolean;
  /** Run a catch-up `tick` immediately when transitioning from hidden to visible. Default `true`. */
  runOnResume?: boolean;
  /** Document to observe for visibility; defaults to global `document`. */
  doc?: Document | null;
};

/**
 * Runs `tick` every `intervalMs` only while the page is visible. Clears the timer while hidden
 * (0 wakeups/s in parked tabs) and resumes (running an immediate catch-up tick by default) when
 * visible again. Returning `false` from `tick` stops the interval permanently.
 */
export function startVisibleInterval(
  tick: () => boolean | void,
  intervalMs: number,
  options: VisibleIntervalOptions = {},
): () => void {
  const doc = options.doc === undefined ? (typeof document === "undefined" ? undefined : document) : options.doc;
  const runOnResume = options.runOnResume ?? true;
  let timer: ReturnType<typeof setInterval> | undefined;
  let stopped = false;

  const stopTimer = () => {
    if (timer !== undefined) {
      clearInterval(timer);
      timer = undefined;
    }
  };
  const stopAll = () => {
    if (stopped) return;
    stopped = true;
    stopTimer();
    unsubscribe();
  };
  const runTick = () => {
    if (stopped) return;
    if (tick() === false) stopAll();
  };
  const arm = () => {
    if (stopped || timer !== undefined || intervalMs <= 0) return;
    timer = setInterval(runTick, intervalMs);
  };
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (stopped) return;
    if (hidden) {
      stopTimer();
    } else {
      if (runOnResume) runTick();
      if (!stopped) arm();
    }
  }, doc);

  if (!isPageHidden(doc)) {
    if (options.immediate) runTick();
    if (!stopped) arm();
  }

  return stopAll;
}

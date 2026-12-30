import { getMediaQuery, REDUCED_MOTION_QUERY } from "../../../ui/mediaQuery";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";

const ACTIVE_CLASS = "is-shimmer-active";
const CONTINUOUS_CLASS = "is-shimmer-continuous";
const NOOP = () => {};
const SHIMMER_ROOT_ATTRIBUTES = [
  "data-reduced-motion",
  "data-status-indicators",
  "data-cmux-motion",
  "data-agent-motion",
  "data-cmux-page-hidden",
  "data-thinking-shimmer",
  // The continuous period (`--cv-shimmer-period`) lives in the root's style.
  "style",
] as const;

const observers = new WeakMap<
  Document,
  {
    observer: IntersectionObserver;
    targets: Map<Element, (visible: boolean) => void>;
  }
>();

type ShimmerEnvironment = {
  reducedMotion: MediaQueryList | undefined;
  listeners: Set<() => void>;
  snapshot: (() => void)[] | null;
  stop: () => void;
};

const environments = new WeakMap<Document, ShimmerEnvironment>();

function subscribeEnvironment(
  document: Document,
  window: Window & typeof globalThis,
  onChange: () => void,
): { reducedMotion: MediaQueryList | undefined; unsubscribe: () => void } {
  let env = environments.get(document);
  if (!env) {
    const listeners = new Set<() => void>();
    const notify = () => {
      const size = listeners.size;
      if (size === 0) return;
      if (size === 1) {
        listeners.values().next().value!();
        return;
      }
      let snap = created.snapshot;
      if (snap === null) {
        snap = Array.from(listeners);
        created.snapshot = snap;
      }
      for (let i = 0; i < snap.length; i += 1) {
        const listener = snap[i]!;
        if (listeners.has(listener)) listener();
      }
    };
    const reducedMotion = getMediaQuery(REDUCED_MOTION_QUERY, window);
    const stopRoot = observeRootAttributes(document, SHIMMER_ROOT_ATTRIBUTES, notify);
    document.addEventListener("visibilitychange", notify);
    reducedMotion?.addEventListener("change", notify);
    const created: ShimmerEnvironment = {
      reducedMotion,
      listeners,
      snapshot: null,
      stop: () => {
        stopRoot();
        document.removeEventListener("visibilitychange", notify);
        reducedMotion?.removeEventListener("change", notify);
      },
    };
    env = created;
    environments.set(document, env);
  }
  env.listeners.add(onChange);
  env.snapshot = null;
  const current = env;
  let active = true;
  return {
    reducedMotion: current.reducedMotion,
    unsubscribe: () => {
      if (!active) return;
      active = false;
      if (current.listeners.delete(onChange)) current.snapshot = null;
      if (current.listeners.size === 0) {
        current.stop();
        if (environments.get(document) === current) environments.delete(document);
      }
    },
  };
}

function observeVisibility(element: HTMLElement, onVisible: (visible: boolean) => void) {
  const document = element.ownerDocument;
  const Observer = document.defaultView?.IntersectionObserver;
  if (!Observer) {
    onVisible(true);
    return NOOP;
  }
  let shared = observers.get(document);
  if (!shared) {
    const targets = new Map<Element, (visible: boolean) => void>();
    const observer = new Observer((entries) => {
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        targets.get(entry.target)?.(entry.isIntersecting);
      }
    });
    shared = { observer, targets };
    observers.set(document, shared);
  }
  shared.targets.set(element, onVisible);
  shared.observer.observe(element);
  return () => {
    shared.targets.delete(element);
    shared.observer.unobserve(element);
    if (shared.targets.size === 0) {
      shared.observer.disconnect();
      observers.delete(document);
    }
  };
}

/** When a label's sweeps run: the first `firstMs` after it shows, then one every `everyMs`, each `sweepMs` long. */
export type ShimmerCadence = { firstMs: number; sweepMs: number; everyMs: number };

/** The shipped cadence: a one-second sweep every four seconds (`--cv-shimmer-sweep-duration`, 1s). */
export const DEFAULT_SHIMMER_CADENCE: ShimmerCadence = { firstMs: 600, sweepMs: 1000, everyMs: 4000 };

/** A look's continuous pass (thinkingLook.ts `shimmer: "continuous"`): its period in ms, or undefined
 * for the default cadence. The period is the root's `--cv-shimmer-period`. */
function continuousPeriod(root: HTMLElement): number | undefined {
  if (root.dataset.thinkingShimmer !== "continuous") return undefined;
  const period = Number.parseFloat(root.style.getPropertyValue("--cv-shimmer-period"));
  return Number.isFinite(period) && period > 0 ? period : 1250;
}

/** Each visible label gets a one-second CSS sweep, then rests for three seconds. A `cadence` other than
 * the default (the pacing gallery's candidates, ShimmerPacing.gallery.tsx) also sets the sweep's CSS
 * duration on the label, so the class and the animation end together. Under a look's continuous
 * shimmer the sweep instead loops in CSS with no rest, every label on one wall-clock phase (a negative
 * delay from `Date.now()`), so the live line and the running rows sweep together; this sets no timer then. */
export function startShimmerCadence(element: HTMLElement, cadence = DEFAULT_SHIMMER_CADENCE): () => void {
  const { firstMs, sweepMs, everyMs } = cadence;
  if (cadence !== DEFAULT_SHIMMER_CADENCE) element.style.setProperty("--cv-shimmer-sweep-duration", `${sweepMs}ms`);
  const document = element.ownerDocument;
  const window = document.defaultView;
  if (!window) return NOOP;
  const root = document.documentElement;
  let visible = false;
  let running = false;
  let initial: number | undefined;
  let active: number | undefined;
  let interval: number | undefined;
  let runningPeriod: number | undefined;
  let reducedMotion: MediaQueryList | undefined;

  const stop = () => {
    running = false;
    window.clearTimeout(initial);
    window.clearTimeout(active);
    window.clearInterval(interval);
    initial = active = interval = undefined;
    element.classList.remove(ACTIVE_CLASS, CONTINUOUS_CLASS);
    element.style.removeProperty("--cv-shimmer-delay");
    runningPeriod = undefined;
  };
  const sweep = () => {
    element.classList.add(ACTIVE_CLASS);
    active = window.setTimeout(() => {
      element.classList.remove(ACTIVE_CLASS);
      active = undefined;
    }, sweepMs);
  };
  const update = () => {
    if (!visible || document.hidden || root.hasAttribute("data-cmux-page-hidden")) {
      if (running) stop();
      return;
    }
    const blocked =
      reducedMotion?.matches ||
      root.dataset.reducedMotion === "true" ||
      root.dataset.statusIndicators === "static" ||
      root.dataset.cmuxMotion === "off" ||
      root.dataset.cmuxMotion === "reduced" ||
      root.dataset.agentMotion === "off" ||
      root.dataset.agentMotion === "reduced";
    if (blocked) {
      if (running) stop();
      return;
    }
    const period = continuousPeriod(root);
    if (running && period === runningPeriod) return;
    stop();
    running = true;
    runningPeriod = period;
    if (period !== undefined) {
      element.style.setProperty("--cv-shimmer-delay", `${-(Date.now() % period)}ms`);
      element.classList.add(CONTINUOUS_CLASS);
      return;
    }
    initial = window.setTimeout(() => {
      initial = undefined;
      sweep();
      interval = window.setInterval(sweep, everyMs);
    }, firstMs);
  };
  const env = subscribeEnvironment(document, window, update);
  reducedMotion = env.reducedMotion;
  const unobserve = observeVisibility(element, (intersecting) => {
    visible = intersecting;
    update();
  });
  return () => {
    unobserve();
    env.unsubscribe();
    stop();
  };
}

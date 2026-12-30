// The width a row's hover-only controls cover at the end of its text (ui/motion/motion.css
// `.ui-reveal-text`): each controls element passed to `revealControls` writes its own width, as
// `--ui-reveal-controls-w`, on the nearest `.ui-reveal-host` or `[data-reveal-host]` (else its parent), and again whenever it
// changes size (a translated label, a control that comes and goes). Opacity does not take an element
// out of layout, so a hidden one still measures.
//
// A host marked `data-reveal-overlap` has words that do not always run to the controls (a line whose
// chevron follows its words, the controls before its time): there the cover is only the part of the
// controls that lies over the words (0 when the words end before them), and the host carries
// `data-reveal-crowded` while a `.ui-reveal-under` mark (that chevron) lies under the controls, so
// the mark gives way too. Its words fade at their end only where something is cut: at rest while
// they overflow (`data-reveal-cut`), on hover while the controls lie over them (`data-reveal-covers`);
// a short line keeps its last letters whole. Those depend on where the words end, so the words and
// the host are measured as well.

// The reveal's rules (.ui-reveal, .ui-reveal-text) come with the ref, so every row that uses it has them.
import "./motion/motion.css";
import { observeElementResizeBatch, type BatchResizeListener } from "./sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

const HOST = ".ui-reveal-host, [data-reveal-host]";
const VAR = "--ui-reveal-controls-w";
const CROWDED = "data-reveal-crowded";
const COVERS = "data-reveal-covers";
const CUT = "data-reveal-cut";

const mark = (host: HTMLElement, name: string, on: boolean) => {
  if (on !== host.hasAttribute(name)) host.toggleAttribute(name, on);
};

const hostOf = (controls: Element) => (controls.closest(HOST) ?? controls.parentElement) as HTMLElement | null;

/// How far the controls lie over `under`, along the line (from its end side): 0 when apart.
function overlap(controls: DOMRect, under: DOMRect, rtl: boolean): number {
  if (under.width === 0) return 0;
  const over = rtl ? Math.min(under.right, controls.right) - under.left : under.right - controls.left;
  return Math.max(0, Math.min(controls.width, over));
}

type CoverPlan = {
  host: HTMLElement;
  width: string;
  overlapMode: boolean;
  crowded: boolean;
  covers: boolean;
  cut: boolean;
};

function readCover(controls: Element): CoverPlan | undefined {
  const host = hostOf(controls);
  if (!host) return undefined;
  const box = controls.getBoundingClientRect();
  let cover = box.width;
  let overlapMode = false;
  let crowded = false;
  let cut = false;
  if (host.hasAttribute("data-reveal-overlap")) {
    overlapMode = true;
    // The host's own window: a test's DOM (or another frame) has no global getComputedStyle.
    const view = host.ownerDocument.defaultView;
    const rtl = view ? view.getComputedStyle(host).direction === "rtl" : host.closest("[dir=rtl]") !== null;
    const text = host.querySelector(".ui-reveal-text");
    cover = text ? overlap(box, text.getBoundingClientRect(), rtl) : 0;
    const unders = host.querySelectorAll(".ui-reveal-under");
    for (let i = 0; i < unders.length; i += 1) {
      if (overlap(box, unders[i]!.getBoundingClientRect(), rtl) > 0) {
        crowded = true;
        break;
      }
    }
    cut = text !== null && text.scrollWidth > text.clientWidth + 1;
  }
  return { host, width: `${Math.ceil(cover)}px`, overlapMode, crowded, covers: cover > 0, cut };
}

function applyCover(plan: CoverPlan) {
  if (plan.overlapMode) {
    mark(plan.host, CROWDED, plan.crowded);
    mark(plan.host, COVERS, plan.covers);
    mark(plan.host, CUT, plan.cut);
  }
  if (plan.host.style.getPropertyValue(VAR) !== plan.width) plan.host.style.setProperty(VAR, plan.width);
}

function write(controls: Element) {
  const plan = readCover(controls);
  if (plan) applyCover(plan);
}

// The controls of each measured host: a resize of the host or its words measures them again.
const controlsOf = new WeakMap<Element, Element>();

type HiddenFlush = { pending: Set<Element>; stop: () => void };
const hiddenFlushByDoc = new WeakMap<Document, HiddenFlush>();

function deferCover(controls: Element, doc: Document): void {
  let state = hiddenFlushByDoc.get(doc);
  if (!state) {
    const pending = new Set<Element>();
    const stop = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      if (hiddenFlushByDoc.get(doc) === current) hiddenFlushByDoc.delete(doc);
      stop();
      if (pending.size === 0) return;
      const plans: CoverPlan[] = [];
      for (const el of pending) {
        if (!el.isConnected) continue;
        const plan = readCover(el);
        if (plan) plans.push(plan);
      }
      pending.clear();
      for (let i = 0; i < plans.length; i += 1) applyCover(plans[i]!);
    }, doc);
    const current: HiddenFlush = { pending, stop };
    hiddenFlushByDoc.set(doc, current);
    state = current;
  }
  state.pending.add(controls);
}

function cancelDeferredCover(controls: Element): void {
  const doc = controls.ownerDocument;
  if (!doc) return;
  const state = hiddenFlushByDoc.get(doc);
  if (!state || !state.pending.delete(controls)) return;
  if (state.pending.size === 0) {
    state.stop();
    if (hiddenFlushByDoc.get(doc) === state) hiddenFlushByDoc.delete(doc);
  }
}

// Shared per-window batch listener: Phase 1 deduplicates targets and reads geometry while layout is
// clean, then returns a Phase 2 write thunk so sibling rows and other shared-hub observers never
// interleave DOM writes with reads during resize waves. Hidden/parked tabs defer measurements until
// visibility returns, avoiding background getBoundingClientRect/getComputedStyle work.
const onRevealResize: BatchResizeListener = (entries) => {
  const len = entries.length;
  if (len === 0) return;
  if (len === 1) {
    const target = entries[0]?.target;
    if (!target) return;
    const controls = controlsOf.get(target) ?? target;
    const doc = controls.ownerDocument;
    if (doc && isPageHidden(doc)) {
      deferCover(controls, doc);
      return;
    }
    const plan = readCover(controls);
    if (!plan) return;
    return () => applyCover(plan);
  }
  const seen = new Set<Element>();
  const plans: CoverPlan[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i];
    if (!entry?.target) continue;
    const controls = controlsOf.get(entry.target) ?? entry.target;
    if (seen.has(controls)) continue;
    seen.add(controls);
    const doc = controls.ownerDocument;
    if (doc && isPageHidden(doc)) {
      deferCover(controls, doc);
      continue;
    }
    const plan = readCover(controls);
    if (plan) plans.push(plan);
  }
  if (plans.length === 0) return;
  return () => {
    for (let i = 0; i < plans.length; i += 1) applyCover(plans[i]!);
  };
};

/// A callback ref for a row's trailing controls: it measures them for the row's text's cover. Once
/// they leave (a row that turns out to be a teammate's draws none) the row's text covers nothing.
export function revealControls(el: HTMLElement | null): (() => void) | void {
  if (!el) return;
  const doc = el.ownerDocument;
  if (doc && isPageHidden(doc)) deferCover(el, doc);
  else write(el);
  const stopEl = observeElementResizeBatch(el, onRevealResize);
  const host = hostOf(el);
  const text = host?.hasAttribute("data-reveal-overlap") ? host.querySelector(".ui-reveal-text") : null;
  let stopHost: (() => void) | undefined;
  let stopText: (() => void) | undefined;
  if (host && text) {
    controlsOf.set(host, el);
    controlsOf.set(text, el);
    stopHost = observeElementResizeBatch(host, onRevealResize);
    stopText = observeElementResizeBatch(text, onRevealResize);
  }
  return () => {
    cancelDeferredCover(el);
    stopEl();
    if (stopHost) stopHost();
    if (stopText) stopText();
    if (host && text) {
      if (controlsOf.get(host) === el) controlsOf.delete(host);
      if (controlsOf.get(text) === el) controlsOf.delete(text);
    }
    if (!host) return;
    host.style.removeProperty(VAR);
    mark(host, CROWDED, false);
    mark(host, COVERS, false);
    mark(host, CUT, false);
  };
}

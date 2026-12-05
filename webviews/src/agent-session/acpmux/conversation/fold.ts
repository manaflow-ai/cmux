// Collapsibles (tool groups, tool/command rows, MCP calls, folded thought, settled run) take their new height in one frame; no height, max-height or clip is animated (cmuxterm-hq docs/design/transcript-motion-model.md rule 7).
// An open draws the body at full height and fades its ink in over the micro step (120 ms). A close fades the ink out over the exit lead (exitLead.ts, 40 ms) while keeping height, then removes the body in one frame.
// Only opacity moves, so VirtualTranscript's observer places rows once before paint, not every frame. The chevron turns on the fold's token (conversation.css `.cv-rotor`).
// Reduce Motion, host animation switches (`data-agent-motion="off"`, `data-cmux-motion` off or reduced, a 0 ms token) and pages without Web Animations skip the fade.
import { useLayoutEffect, useRef, useState, type RefObject } from "react";
import { MOTION_EASE_OUT, MOTION_MS, MOTION_SETTLE, MOTION_SETTLE_MS } from "../../../motion/scale.generated";
import { isAgentMotionOff } from "../../shared/motion";
import { declareMove } from "../../../layout/motionContract";
import { EXIT_EASING, exitLeadMs } from "./exitLead";

/// The fold's duration token, set by conversation.css from `--cmux-motion-settle` (the shared web fold length, schemas/motion-scale); the chevron reads it too.
export const FOLD_DURATION_VAR = "--cv-fold-duration";
/// The fold's curve token (`--cmux-ease-settle`).
export const FOLD_EASE_VAR = "--cv-fold-ease";
/// The value when the page has no token (a test DOM, a failed stylesheet).
export const FOLD_FALLBACK_MS = MOTION_SETTLE_MS;

/// A CSS time ("190ms", ".19s") in ms; undefined if not one.
export function cssTimeMs(value: string): number | undefined {
  // A token capped with `min()` (composerStates.css SEND-SLIM): the least time.
  const capped = /^\s*min\((.*)\)\s*$/.exec(value);
  if (capped) {
    const times = capped[1]!.split(",").map(cssTimeMs);
    return times.some((time) => time === undefined) ? undefined : Math.min(...(times as number[]));
  }
  const match = /^\s*(-?[\d.]+)(ms|s)\s*$/.exec(value);
  if (!match) return undefined;
  const amount = Number(match[1]);
  if (!Number.isFinite(amount)) return undefined;
  return Math.max(0, match[2] === "s" ? amount * 1000 : amount);
}

/// `node`'s computed style via its own window (a test DOM has no global one).
function styleOf(node: Element): CSSStyleDeclaration | undefined {
  return node.ownerDocument.defaultView?.getComputedStyle(node);
}

/// Looks for a reader's toggle (`data-fold-look` on an ancestor, gallery `agent-pane.tool-toggle-motion`): `settle` and `stack` (shipped) use the fold token; `quick` at most 80 ms; `jump` no fade.
export type FoldLook = "settle" | "stack" | "quick" | "jump";
export const FOLD_LOOKS: readonly FoldLook[] = ["settle", "stack", "quick", "jump"];
export function foldLook(node: Element): FoldLook {
  const look = node.closest("[data-fold-look]")?.getAttribute("data-fold-look");
  return FOLD_LOOKS.includes(look as FoldLook) ? (look as FoldLook) : "settle";
}

/// What the fold reads from the page; tests swap these.
export const foldMotion = {
  /// The fold's duration on `node`, in ms.
  duration: (node: Element): number => {
    const style = styleOf(node);
    // A host move duration of 0 (Reduce Motion, animation off) folds at once.
    if (cssTimeMs(style?.getPropertyValue("--agent-motion-move") ?? "") === 0) return 0;
    const ms = cssTimeMs(style?.getPropertyValue(FOLD_DURATION_VAR) ?? "") ?? FOLD_FALLBACK_MS;
    const look = foldLook(node);
    return look === "jump" ? 0 : look === "quick" ? Math.min(ms, MOTION_MS.quick) : ms;
  },
  /// The settle curve (`--cv-fold-ease`), or its generated copy.
  easing: (node: Element): string => styleOf(node)?.getPropertyValue(FOLD_EASE_VAR).trim() || MOTION_SETTLE,
  reducedMotion: (): boolean =>
    typeof window !== "undefined" && window.matchMedia?.("(prefers-reduced-motion: reduce)").matches === true,
};

/// Whether a fold may move now: the pane's switch, Reduce Motion, and the app's motion gate (`data-cmux-motion`, as ui/motion/motionMode.ts reads it).
function motionAllowed(): boolean {
  const gate = typeof document === "undefined" ? undefined : document.documentElement.dataset.cmuxMotion;
  return !isAgentMotionOff() && gate !== "off" && gate !== "reduced" && !foldMotion.reducedMotion();
}

/// How long a fold on `node` plays; 0 means it applies at once.
export function foldMs(node: HTMLElement | null): number {
  if (!node || typeof node.animate !== "function" || !motionAllowed()) return 0;
  return foldMotion.duration(node);
}

// A row resizing in its own steps (an opened run's steps, stepWindow.tsx) changes layout before ResizeObserver reports. The virtualizer places it synchronously in this window even if scrolling released its header anchor. Expiry is an O(1) check on resize; no timer or walk, and elements are weakly held.
const heightFolds = new WeakMap<Element, number>();
const HEIGHT_FOLD_SETTLE_MS = 50; // motion-allow: measurement grace after a fold, not an animation
/// When the latest height fold anywhere ends (with its settle): an O(1) check for the transcript's
/// follow step, which must not ease rows the fold itself is moving.
let heightFoldsUntil = 0;

/// Whether any row's height fold or resize is playing now.
export function heightFoldPlaying(): boolean {
  return performance.now() <= heightFoldsUntil;
}

export function heightFoldInFlight(row: Element): boolean {
  const until = heightFolds.get(row);
  if (until === undefined) return false;
  if (performance.now() <= until) return true;
  heightFolds.delete(row);
  return false;
}

/// Marks the row holding `node` as resizing for `ms` plus a short settle, so rows below are placed before paint (`heightFoldInFlight`).
export function markHeightFold(node: Element, ms: number): void {
  const row = node.closest(".acpmux-row");
  if (!row) return;
  const until = performance.now() + ms + HEIGHT_FOLD_SETTLE_MS;
  heightFolds.set(row, until);
  heightFoldsUntil = Math.max(heightFoldsUntil, until);
}

/// Declares the fold of `node` to the layout-motion contract (schemas/layout-motion/contract.json) for
/// its `ms` and settle: an expand of the row that holds it, so the row, what it holds and the rows it
/// pushes down move as the fold's, whatever started it (a person's click, a key, a script's click).
/// The body takes its new height in one frame (at the open, or after a close's exit lead), so the
/// declared window covers the whole fade.
function declareFold(node: Element, ms: number): void {
  declareMove(
    { event: "expand", scope: "targets", targets: [node.closest(".acpmux-row") ?? node], by: "fold" },
    { ms: ms + HEIGHT_FOLD_SETTLE_MS },
  );
}

const always = () => true;

/// Folds playing now (a body's fade), each with the step that lands it at once (`settleFoldsIn`). Each leaves when it ends, so a walk is O(folds playing).
const settling = new Map<HTMLElement, () => void>();

/// Lands every fold playing inside `root` at once (open at full ink, close shut). Called when the reader takes the view during a fold at the very bottom, so a closing body still holding height can't clamp their scroll.
export function settleFoldsIn(root: Element): void {
  for (const [node, settle] of settling) if (root.contains(node)) settle();
}

/// A gap this long between painted frames means dropped frames (about three at 60 Hz).
export const FOLD_DROP_MS = 50; // motion-allow: a frame-drop threshold, not an animation's duration

/// Clips `node` while pinned shut and marks it `data-fold-clip` for style rules. Reading the clip from inline style (`[style*="overflow"]` in `:has()`, bottomStack.css) made Chromium restyle the page on every inline style write: ~16 ms per rail pointer tick (test/latency/rail-sweep.ts).
export function clipFold(node: HTMLElement, on: boolean): void {
  node.style.overflow = on ? "hidden" : "";
  if (on) node.dataset.foldClip = "";
  else delete node.dataset.foldClip;
}

/// Holds `node` shut (height and opacity 0, body clipped), or with `undefined` restores its own size.
function pin(node: HTMLElement, value: 0 | undefined): void {
  node.style.height = value === undefined ? "" : "0px";
  node.style.opacity = value === undefined ? "" : "0";
  clipFold(node, value !== undefined);
}

/// An open's fade length (ms): the micro step (120 ms), capped by the fold's own token (the `quick` look, a shorter host move).
export function fadeInMs(foldMs: number): number {
  return Math.min(foldMs, MOTION_MS.micro);
}

export type Fold = {
  /// Draw the body while open and while its ink leaves on a close.
  present: boolean;
  /// The body's box (`.cv-fold`), whose ink the fold fades.
  ref: RefObject<HTMLDivElement | null>;
};

/// A collapsible's body: `present` while open or closing, plus the ref for its `.cv-fold` box. Each `open` change after first render applies at once in layout; when `animates()` allows (a folded thought plays only the reader's toggle) the ink fades in over `fadeInMs`, out over the exit lead, from the current ink if a fold turns back midway.
/// With `fadeIn` false an open draws at full ink (Leo, 2026-10-24: "No fade in. Just boom ... Fade
/// out, yes"); it still fades out.
export function useFold(open: boolean, animates: () => boolean = always, fadeIn = true): Fold {
  const ref = useRef<HTMLDivElement>(null);
  const [closing, setClosing] = useState(false);
  const [shownOpen, setShownOpen] = useState(open);
  if (shownOpen !== open) {
    setShownOpen(open);
    // A body whose ink leaves stays drawn until it has; otherwise it goes now.
    setClosing(!open && motionAllowed() && animates());
  }
  const running = useRef<Animation | undefined>(undefined);
  /// Stops the active fade's policy observer. It lives only while a fade runs, so a settings change can land it without a page-wide observer per collapsible.
  const stopMotionWatch = useRef<(() => void) | undefined>(undefined);
  const unwatchMotion = () => {
    stopMotionWatch.current?.();
    stopMotionWatch.current = undefined;
  };
  // A theme update can cancel Web Animations mid-fade (e.g. animations turned off). Detach handlers before replacing a running animation so a reversal can't finish the new fold early.
  const cancelRunning = () => {
    const animation = running.current;
    running.current = undefined;
    if (ref.current) settling.delete(ref.current);
    if (!animation) return;
    animation.onfinish = null;
    animation.oncancel = null;
    animation.cancel();
  };
  // The `open` last drawn: the first render and a StrictMode re-run play nothing.
  const played = useRef(open);
  useLayoutEffect(() => {
    if (played.current === open) return;
    played.current = open;
    unwatchMotion();
    const node = ref.current;
    // The current ink: below 1 while a fade turns back midway.
    const turning = running.current !== undefined;
    const ink = node && turning ? Number(styleOf(node)?.opacity ?? 1) : 1;
    cancelRunning();
    // A box a close left pinned shut reopens at its own size.
    if (node) pin(node, undefined);
    // A row a bottom fold slides as whole rows (App.tsx, `data-bottom-fold`: "Worked for") plays no fade; the thread's slide is the motion.
    const full = node && !node.closest("[data-bottom-fold]") && animates() ? foldMs(node) : 0;
    if (node && !node.closest("[data-bottom-fold]")) declareFold(node, full);
    const shut = () => {
      if (node) pin(node, 0);
      setClosing(false);
    };
    if (!node || full <= 0) {
      if (!open) shut();
      else setClosing(false);
      return;
    }
    const from = Number.isFinite(ink) ? Math.max(0, Math.min(1, ink)) : 1;
    let animation: Animation;
    if (open) {
      const start = turning ? from : 0;
      const ms = fadeIn ? fadeInMs(full) * (1 - start) : 0;
      if (ms < 1) return;
      animation = node.animate([{ opacity: start }, { opacity: 1 }], { duration: ms, easing: MOTION_EASE_OUT });
    } else {
      // A close removes text first (exitLead.ts): ink goes over the lead while height holds, then the body shuts in one frame (Leo, 2026-11-21: "we must
      // hide text faster and sooner").
      const ms = exitLeadMs(full, from, node);
      if (ms < 1) return shut();
      animation = node.animate([{ opacity: from }, { opacity: 0 }], {
        duration: ms,
        easing: EXIT_EASING,
        fill: "forwards",
      });
    }
    running.current = animation;
    const land = () => {
      if (running.current !== animation) return;
      running.current = undefined;
      settling.delete(node);
      unwatchMotion();
      animation.onfinish = null;
      animation.oncancel = null;
      // Pinned shut before the fill lets go, in this task, so the body never flashes back.
      if (!open) pin(node, 0);
      animation.cancel();
      if (!open) setClosing(false);
    };
    animation.onfinish = land;
    animation.oncancel = land;
    settling.set(node, land);
    // Reduce Motion can leave fade tokens nonzero while the move token is zero: the fade lands at once.
    const Observer = node.ownerDocument.defaultView?.MutationObserver;
    const root = node.ownerDocument.documentElement;
    if (Observer && root) {
      const observer = new Observer(() => {
        if (running.current === animation && foldMs(node) <= 0) land();
      });
      observer.observe(root, { attributes: true, attributeFilter: ["style", "data-agent-motion", "data-cmux-motion"] });
      stopMotionWatch.current = () => observer.disconnect();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps -- only a change of `open` plays the fold
  }, [open]);
  useLayoutEffect(
    () => () => {
      unwatchMotion();
      cancelRunning();
    },
    [],
  );
  return { present: open || closing, ref };
}

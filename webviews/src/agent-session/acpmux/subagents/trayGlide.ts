import { createSharedResizeObserver, type SharedResizeObserverHandle } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { createContext, useCallback, useContext, useInsertionEffect, useLayoutEffect, useRef } from "react";
import { motionToken } from "../../../ui/motion/motionTokens";
import { TEXT_ROLL_WIDTH } from "../../../ui/motion/TextRoll";
import { cssTimeMs } from "../conversation/fold";
import { motionAllowed } from "./trayMotionModel";

/// The glides `useGlide` starts, told apart from a node's other animations.
const GLIDE = "acpmux-glide";
/// A Tick's width ease (TextRoll's): the one animation that already carries the parts after it.
const SLIDE = TEXT_ROLL_WIDTH;
const SUBTREE_OPTS = { subtree: true } as const;

function hasSlideAnimation(node: HTMLElement): boolean {
  const animations = node.getAnimations(SUBTREE_OPTS);
  for (let i = 0; i < animations.length; i += 1) {
    if (animations[i]!.id === SLIDE) return true;
  }
  return false;
}

/// The parts of `row` that `selector` names move to a new place as one glide instead of a jump (Leo,
/// 2026-11-09, on the hat's "+2 more" and time: "the animations don't track properly to squishy"):
/// whatever moves them (a count that grows a digit, a mark or a failed count joining before them), each
/// slides from where it was drawn to where it now lies, on transform alone, on the slide's clock.
/// - A change React renders: where it was drawn comes from the last laid-out places plus any glide in
///   flight included, so a change mid-glide carries on from the drawn place (interruptible); where it
///   lies is read after this commit's own width eases have started (`Tick` slide, a child's layout
///   effect, which runs first), so a part those eases already carry is not moved twice.
/// - A change only a child renders (a count's old digits leaving once its roll ends, "+10" to "+9"): a
///   ResizeObserver on the row's children sees the size change, and the parts glide from their last
///   laid-out place plus whatever offset they are still drawn at. While a width ease runs in the row,
///   that ease owns the movement and nothing glides on top of it.
/// - A change a child renders that moves the parts by its own width (the subagent icons' held count,
///   HatFaces.tsx): the child glides from the last laid-out places in its own layout effect, before
///   the browser paints the new layout. The ResizeObserver would see it a
///   layout too late: Chrome scores the jump as layout shift though a translate puts it back before
///   paint (20 subagents joining: 0.013 against the feel harness's 0.01).
/// A row that changed width (a window resize) puts every part in its place at once, cancelling a glide
/// in flight, and so does every change while motion may not run.
export function useGlide(rowRef: { readonly current: HTMLElement | null }, selector: string): () => void {
  const rowRendered = useRef(false);
  const laid = useRef<Placed | undefined>(undefined);
  const observer = useRef<SharedResizeObserverHandle | undefined>(undefined);
  const stopVisibility = useRef<(() => void) | undefined>(undefined);
  const pendingResize = useRef(false);
  const observedChildren = useRef(new Set<Element>());
  const glideChild = useCallback(() => {
    // If the row also rendered, its layout effect runs after its children's and owns this move.
    const node = rowRef.current;
    if (!node || rowRendered.current || !laid.current) return;
    laid.current = glideFrom(node, selector, stillDrawnAt(laid.current));
  }, [rowRef, selector]);
  // Marks that this row rendered in the current commit before any child layout effect runs
  // (React runs insertion effects before layout effects), without forcing layout during render.
  useInsertionEffect(() => {
    rowRendered.current = true;
  });
  useLayoutEffect(() => {
    rowRendered.current = false;
    const node = rowRef.current;
    if (!node) return;
    // While a TextRoll width ease (SLIDE) is running in the row, that ease owns horizontal movement
    // and laid.current does not reflect its mid-flight offset: skip starting a glide on top of it.
    const easing = hasSlideAnimation(node);
    const first = !easing && laid.current ? stillDrawnAt(laid.current) : undefined;
    laid.current = glideFrom(node, selector, first);
    // Watch every child the row has now, so a child that changes size on its own moves the parts too.
    if (!observer.current) {
      const doc = node.ownerDocument;
      stopVisibility.current = onPageVisibilityChange((hidden) => {
        if (!hidden && pendingResize.current) {
          pendingResize.current = false;
          const current = rowRef.current;
          if (current && laid.current) laid.current = glideFrom(current, selector, undefined);
        }
      }, doc);
      observer.current = createSharedResizeObserver(() => {
        const current = rowRef.current;
        if (!current || !laid.current) return;
        if (isPageHidden(current.ownerDocument)) {
          pendingResize.current = true;
          return;
        }
        // A width ease in the row (Tick slide) carries what follows it; don't glide on top of it. A roll
        // or a crossfade (opacity, transform) moves nothing after it, so it never stops a glide: the
        // subagent icon row widening while the count rolls still glides the kinds after it.
        const easing = hasSlideAnimation(current);
        const plan = planGlideFrom(current, selector, easing ? undefined : stillDrawnAt(laid.current), true);
        if (!plan) return;
        return () => {
          if (!current.isConnected) return;
          laid.current = applyGlidePlan(plan);
        };
      });
    }
    const observed = observedChildren.current;
    const children = node.children;
    let unchanged = children.length === observed.size;
    if (unchanged) {
      for (let i = 0; i < children.length; i += 1) {
        if (!observed.has(children[i]!)) {
          unchanged = false;
          break;
        }
      }
    }
    if (!unchanged) {
      const next = new Set<Element>();
      for (let i = 0; i < children.length; i += 1) next.add(children[i]!);
      for (const prev of observed) {
        if (!next.has(prev)) {
          observer.current.unobserve(prev);
          observed.delete(prev);
        }
      }
      for (const child of next) {
        if (!observed.has(child)) {
          observer.current.observe(child);
          observed.add(child);
        }
      }
    }
  });
  useLayoutEffect(
    () => () => {
      stopVisibility.current?.();
      stopVisibility.current = undefined;
      observer.current?.disconnect();
      observedChildren.current.clear();
    },
    [],
  );
  return glideChild;
}

/// A child of this row can start its glide in the same commit that changes its width.
export const GlideRow = createContext<(() => void) | undefined>(undefined);

/// For a child of a gliding row whose own render moves the parts after it by `width` (HatFaces' held
/// count): a change to `width` glides them in this commit, before the browser lays out, so the move
/// never reads as layout shift.
export function useGlideAround(width: number): void {
  const glide = useContext(GlideRow);
  const was = useRef(width);
  useLayoutEffect(() => {
    if (was.current === width) return;
    was.current = width;
    glide?.();
  }, [glide, width]);
}

/// Where the parts sit in a row, from its left edge, and the row's width.
type Placed = { width: number; at: Map<Element, number> };

/// Where each part was last laid out, plus the offset a glide still draws it at.
function stillDrawnAt(laid: Placed): Placed {
  const at = new Map<Element, number>();
  for (const [part, left] of laid.at) at.set(part, left + glideOffset(part));
  return { width: laid.width, at };
}

function readTranslateX(part: Element): number {
  const translate = part.ownerDocument.defaultView?.getComputedStyle(part).translate ?? "";
  return Number.parseFloat(translate) || 0;
}

/// The horizontal offset a running glide draws `part` at (its animated `translate`), 0 when none.
function glideOffset(part: Element): number {
  const animations = part.getAnimations();
  for (let i = 0; i < animations.length; i += 1) {
    if (animations[i]!.id === GLIDE) return readTranslateX(part);
  }
  return 0;
}

type GlidePlan = {
  placed: Placed;
  cancel: Animation[];
  animate: { part: HTMLElement; delta: number }[];
  duration: number;
  easing: string;
};

/// Reads the row and its gliding parts in one clean Phase-1 pass (no animation cancels or starts).
function planGlideFrom(
  node: HTMLElement,
  selector: string,
  first: Placed | undefined,
  fromObserver = false,
): GlidePlan | undefined {
  const origin = node.getBoundingClientRect();
  // Ignore hidden-tab 0x0 collapse once a visible row was measured so tab switches do not glide from 0.
  if (fromObserver && origin.width <= 0 && origin.height <= 0 && first && first.width > 0) return undefined;
  const duration = cssTimeMs(motionToken(node, "--agent-motion-move")) ?? 180;
  const moves =
    first !== undefined && Math.abs(origin.width - first.width) < 0.5 && duration > 0 && motionAllowed(node);
  const easing = motionToken(node, "--agent-ease-out") || "ease-out";
  const at = new Map<Element, number>();
  const cancel: Animation[] = [];
  const animate: { part: HTMLElement; delta: number }[] = [];
  for (const part of node.querySelectorAll<HTMLElement>(selector)) {
    const animations = part.getAnimations();
    let hasGlide = false;
    for (let i = 0; i < animations.length; i += 1) {
      const animation = animations[i]!;
      if (animation.id === GLIDE) {
        cancel.push(animation);
        hasGlide = true;
      }
    }
    const offset = hasGlide ? readTranslateX(part) : 0;
    const left = part.getBoundingClientRect().left - origin.left - offset;
    at.set(part, left);
    const from = moves ? first.at.get(part) : undefined;
    if (from === undefined || Math.abs(from - left) < 0.5) continue;
    animate.push({ part, delta: from - left });
  }
  return { placed: { width: origin.width, at }, cancel, animate, duration, easing };
}

function applyGlidePlan(plan: GlidePlan): Placed {
  for (const glide of plan.cancel) glide.cancel();
  for (const { part, delta } of plan.animate) {
    const glide = part.animate([{ translate: `${delta}px 0` }, { translate: "0 0" }], {
      duration: plan.duration,
      easing: plan.easing,
    });
    glide.id = GLIDE;
  }
  return plan.placed;
}

/// Puts the parts in their places: each glides from where `first` drew it, unless the row changed
/// width, motion may not run, or there is no `first`, when each lands at once. Returns where they lie.
function glideFrom(node: HTMLElement, selector: string, first: Placed | undefined): Placed {
  return applyGlidePlan(planGlideFrom(node, selector, first, false)!);
}

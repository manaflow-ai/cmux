// Scroll motion for the thread minimap: a JS-driven scroll on a cubic-bezier curve (the browser's
// smooth scroll cannot take a curve), the landing highlight on a prompt's bubble, and the Reduce
// Motion check both use. One scroll runs per scroller; the reader's own wheel, touch, pointer or key
// ends it where it is.
import { bezierAt, type CubicBezier } from "../../../ui/cubicBezier";
import { motionToken } from "../../../ui/motion/motionTokens";
import { HIGHLIGHT_EASING, HIGHLIGHT_MS } from "./model";
import { railOwnsWheel } from "./railWheel";
import { userScrollIntent } from "../conversation/userScroll";
import { holdMomentum } from "./momentumHold";
import { scrollWrites, writeScrollTop } from "../conversation/scrollController";

const running = new WeakMap<HTMLElement, () => void>();

type CachedWheelScroll = {
  top: number | undefined;
  max: number | undefined;
  expectedWrites: number;
};

type ActiveWheelRide = {
  scroll: CachedWheelScroll;
  retarget(
    duration: number,
    curve: CubicBezier,
    write: (progress: number) => boolean,
    then?: () => void,
    cancelled?: () => void,
  ): void;
};

const activeWheelRides = new WeakMap<HTMLElement, ActiveWheelRide>();

type ScrollerHeightState = {
  height: number;
  ends: Set<() => void>;
};

const heightObservers = new WeakMap<object, ResizeObserver>();
const observedHeights = new WeakMap<Element, ScrollerHeightState>();

function isDomElement(node: HTMLElement): boolean {
  const Element_ =
    (node.ownerDocument?.defaultView as (Window & typeof globalThis) | null)?.Element ?? globalThis.Element;
  return typeof Element_ === "function" && node instanceof Element_;
}

function observerFor(view: Window & typeof globalThis): ResizeObserver | undefined {
  if (typeof view.ResizeObserver !== "function") return undefined;
  let observer = heightObservers.get(view);
  if (observer) return observer;
  observer = new view.ResizeObserver((entries) => {
    for (const entry of entries) {
      const state = observedHeights.get(entry.target);
      if (!state) continue;
      const box = entry.borderBoxSize?.[0];
      const nextHeight = box ? box.blockSize : entry.contentRect.height;
      state.height = nextHeight;
      const ride = activeWheelRides.get(entry.target as HTMLElement);
      if (ride) ride.scroll.max = undefined;
      if (nextHeight <= 0 && state.ends.size > 0) {
        for (const end of Array.from(state.ends)) end();
      }
    }
  });
  heightObservers.set(view, observer);
  return observer;
}

function trackScrollerHeight(
  node: HTMLElement,
  onCollapse: () => void,
): { state: ScrollerHeightState; release(): void } | undefined {
  if (!isDomElement(node)) return undefined;
  const view = node.ownerDocument?.defaultView as (Window & typeof globalThis) | null;
  if (!view) return undefined;
  const observer = observerFor(view);
  if (!observer) return undefined;
  let state = observedHeights.get(node);
  if (!state) {
    state = { height: node.clientHeight, ends: new Set() };
    observedHeights.set(node, state);
    observer.observe(node);
  }
  state.ends.add(onCollapse);
  return {
    state,
    release: () => {
      state.ends.delete(onCollapse);
    },
  };
}

/// Whether a scroll from code is running on `node` (the momentum hold leaves the offset to it).
export const scrollRunning = (node: HTMLElement) => running.has(node);

/// Sent (not bubbling) on a scroller right after this module's motion writes its offset from a frame
/// callback. The browser's own `scroll` event for that write comes on the next frame, after this one
/// paints, so what must move with the scroll on its own frame (the minimap's band) listens for this too.
export const MOTION_SCROLL_EVENT = "acpmux-motion-scroll";

/// Tells `node`'s listeners that a RAF-driven motion just moved it (`MOTION_SCROLL_EVENT`).
/// Never call from React layout work: transcript listeners synchronously commit visible rows.
export function announceScroll(node: HTMLElement): void {
  // A stand-in scroller (a unit test's) may have no document or events of its own.
  if (typeof node.dispatchEvent !== "function") return;
  const Event_ = node.ownerDocument?.defaultView?.Event ?? globalThis.Event;
  if (Event_) node.dispatchEvent(new Event_(MOTION_SCROLL_EVENT));
}

const READER_INPUTS = ["wheel", "pointerdown", "touchstart", "keydown"] as const;
const WHEEL_READER_INPUTS = ["pointerdown", "touchstart", "keydown"] as const;

/// The most of its curve a paced ride plays in one painted frame (and the follow chase integrates,
/// followChase.ts): a longer frame gap (a page drawing few frames, a commit that started the ride
/// inside a frame's callbacks, so its first step comes a whole frame later) counts as this long.
export const MAX_FRAME_STEP_MS = 1000 / 30;

/// Reduce Motion: the system's, or the app's (its motion tokens are 0 when Reduce Motion is on or
/// ui.animationSpeed is off; AgentPaneTheme.motion).
export function reducedMotion(): boolean {
  if (globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches) return true;
  try {
    const root = document.documentElement;
    if (!root) return false;
    const value = document.defaultView
      ? motionToken(root, "--agent-motion-in", document)
      : getComputedStyle(root).getPropertyValue("--agent-motion-in").trim();
    return value === "0s" || value === "0ms";
  } catch {
    return false;
  }
}

/// Ends the scroll running on `node`, if any, where it is.
export function stopScroll(node: HTMLElement): void {
  running.get(node)?.();
}

/// Scrolls `node` to `target()` over `duration` ms on `curve`. The target is read each frame, so rows
/// that measure meanwhile move the landing with them. A zero duration jumps. Replacing or cancelling
/// the ride notifies `cancelled`; a completed ride calls only `then`. A `paced` ride plays at most
/// MAX_FRAME_STEP_MS of its curve per painted frame, so it is seen as a ride however few frames the
/// page draws (a send's: reader input must always win, and a send is the reader's newest input).
export function animateScroll(
  node: HTMLElement,
  target: () => number,
  duration: number,
  curve: CubicBezier,
  then?: () => void,
  cancelled?: () => void,
  options: { explicit?: boolean; paced?: boolean } = {},
): void {
  const intent = userScrollIntent(node);
  if (intent.isHeld() && !options.explicit) return;
  stopScroll(node);
  let from = node.scrollTop;
  let last = from;
  runScroll(
    node,
    duration,
    curve,
    (progress) => {
      // Transcript placement can adjust the viewport while this motion is running (an older page
      // prepends above it). Rebase the origin by that external delta before writing the next
      // frame, so the jump follows the shared row-id anchor instead of restoring its stale
      // numeric starting offset.
      const externalDelta = node.scrollTop - last;
      if (Math.abs(externalDelta) > 0.5) from += externalDelta;
      const next = from + (target() - from) * progress;
      writeScrollTop(node, next, "glide");
      last = next;
      return true;
    },
    then,
    cancelled,
    false,
    options.explicit,
    options.paced,
  );
  // After any `then`: the ride's landing is where the fling's momentum is held.
  if (running.has(node) || duration <= 0) holdMomentum(node, target);
}

/// An explicit mouse-wheel distance on the same clock as jumps. Each step adds only its own delta
/// to the live offset: the existing row-id anchor owns layout/prepend corrections. A notch headed
/// to the bottom follows that moving end; one parked in history keeps exactly its wheel distance.
export function animateScrollBy(
  node: HTMLElement,
  distance: number,
  duration: number,
  curve: CubicBezier,
  toEnd: boolean,
  finished: () => void,
): { remaining(): number } {
  const domElement = isDomElement(node);
  const scrollState: CachedWheelScroll = activeWheelRides.get(node)?.scroll ?? {
    top: undefined,
    max: undefined,
    expectedWrites: -1,
  };
  let done = 0;
  let previous = 0;
  const left = () => {
    const height = observedHeights.get(node)?.height ?? node.clientHeight;
    return toEnd ? Math.max(0, node.scrollHeight - height - node.scrollTop) : distance - done;
  };
  runScroll(
    node,
    duration,
    curve,
    (progress) => {
      const fraction = previous === 1 ? 1 : (progress - previous) / (1 - previous);
      // Quantize only cumulative mouse-wheel travel. Each incremental write is a whole pixel,
      // so WebKit cannot floor a fractional tail past the target and bounce back. The live
      // offset (including the row-id anchor's own corrections) is never rounded or replaced.
      const next = Math.round(distance * progress);
      const stepDelta = next - done;
      done = next;
      previous = progress;
      if (toEnd) {
        const height = observedHeights.get(node)?.height ?? node.clientHeight;
        const currentTop = node.scrollTop;
        const max = Math.max(0, node.scrollHeight - height);
        scrollState.max = max;
        const remaining = Math.max(0, max - currentTop);
        const nextTop = currentTop > max ? max : currentTop + remaining * fraction;
        if (currentTop <= max && Math.abs(nextTop - currentTop) < 1e-6) return false;
        writeScrollTop(node, nextTop, "glide");
        scrollState.top = Math.max(0, Math.min(max, nextTop));
        scrollState.expectedWrites = scrollWrites(node);
        return true;
      }
      if (stepDelta === 0) return false;
      const canUseCachedTop =
        domElement &&
        scrollState.top !== undefined &&
        scrollState.max !== undefined &&
        scrollWrites(node) === scrollState.expectedWrites &&
        scrollState.top + stepDelta > 0 &&
        scrollState.top + stepDelta < scrollState.max;
      let baseTop: number;
      if (canUseCachedTop) {
        baseTop = scrollState.top!;
      } else {
        baseTop = node.scrollTop;
        if (domElement) {
          const height = observedHeights.get(node)?.height ?? node.clientHeight;
          scrollState.max = Math.max(0, node.scrollHeight - height);
        }
      }
      const nextTop = baseTop + stepDelta;
      writeScrollTop(node, nextTop, "glide");
      if (domElement && scrollState.max !== undefined) {
        scrollState.top = Math.max(0, Math.min(scrollState.max, nextTop));
        scrollState.expectedWrites = scrollWrites(node);
      }
      return true;
    },
    finished,
    finished,
    true,
    false,
    false,
    scrollState,
  );
  return { remaining: left };
}

/// One owner, clock and cleanup path for both jumps and notches. Ordinary rides yield to held user
/// intent and subscribe to its end signal. Wheel rides are explicit and intentionally bypass that
/// subscription: the wheel installer owns native-wheel versus notch arbitration and cancellation.
function runScroll(
  node: HTMLElement,
  duration: number,
  curve: CubicBezier,
  write: (progress: number) => boolean,
  then?: () => void,
  cancelled?: () => void,
  wheel = false,
  explicit = false,
  paced = false,
  wheelScroll?: CachedWheelScroll,
): void {
  const intent = wheel ? undefined : userScrollIntent(node);
  if (intent?.isHeld() && !explicit) return;
  if (wheel && duration > 0 && typeof requestAnimationFrame === "function") {
    const existing = activeWheelRides.get(node);
    if (existing) {
      existing.retarget(duration, curve, write, then, cancelled);
      return;
    }
  }
  stopScroll(node);
  if (duration <= 0 || typeof requestAnimationFrame !== "function") {
    write(1);
    then?.();
    return;
  }
  const doc = node.ownerDocument;
  const owner = wheel ? (doc.defaultView ?? node) : node;
  const inputs = wheel ? WHEEL_READER_INPUTS : READER_INPUTS;
  let currentDuration = duration;
  let currentCurve = curve;
  let currentWrite = write;
  let currentThen = then;
  let currentCancelled = cancelled;
  let start = performance.now();
  // A paced ride's clock: the time it has played, at most MAX_FRAME_STEP_MS a frame.
  let played = 0;
  let last = start;
  let frame = 0;
  let active = true;
  let unsubscribeIntent: (() => void) | undefined;
  let heightTrack: { state: ScrollerHeightState; release(): void } | undefined;
  const hidden = () => {
    if (doc.hidden) end();
  };
  const cleanup = () => {
    active = false;
    cancelAnimationFrame(frame);
    for (const name of inputs) owner.removeEventListener(name, end, wheel);
    if (wheel) doc.removeEventListener("visibilitychange", hidden);
    heightTrack?.release();
    unsubscribeIntent?.();
    if (running.get(node) === end) running.delete(node);
    if (wheel && activeWheelRides.get(node) === wheelHandle) activeWheelRides.delete(node);
  };
  const end = () => {
    if (!active) return;
    cleanup();
    currentCancelled?.();
  };
  const wheelHandle: ActiveWheelRide = {
    scroll: wheelScroll ?? { top: undefined, max: undefined, expectedWrites: -1 },
    retarget(nextDuration, nextCurve, nextWrite, nextThen, nextCancelled) {
      const previousCancelled = currentCancelled;
      currentDuration = nextDuration;
      currentCurve = nextCurve;
      currentWrite = nextWrite;
      currentThen = nextThen;
      currentCancelled = nextCancelled;
      start = performance.now();
      played = 0;
      last = start;
      previousCancelled?.();
    },
  };
  if (wheel) {
    heightTrack = trackScrollerHeight(node, end);
    if (heightTrack && (!node.isConnected || heightTrack.state.height <= 0)) {
      heightTrack.release();
      currentCancelled?.();
      return;
    }
  }
  if (intent) unsubscribeIntent = intent.subscribe(end);
  const step = (now: number) => {
    if (
      wheel &&
      (doc.hidden || (heightTrack ? !node.isConnected || heightTrack.state.height <= 0 : node.clientHeight === 0))
    ) {
      end();
      return;
    }
    if (paced) {
      played += Math.min(MAX_FRAME_STEP_MS, Math.max(0, now - last));
      last = Math.max(last, now);
    }
    const progress = Math.min(1, Math.max(0, (paced ? played : now - start) / currentDuration));
    const moved = currentWrite(bezierAt(currentCurve, progress));
    if (moved) announceScroll(node);
    if (!active) return;
    if (progress < 1) frame = requestAnimationFrame(step);
    else {
      const finish = currentThen;
      cleanup();
      finish?.();
    }
  };
  for (const name of inputs) owner.addEventListener(name, end, { capture: wheel, passive: true });
  if (wheel) {
    doc.addEventListener("visibilitychange", hidden);
    activeWheelRides.set(node, wheelHandle);
  }
  running.set(node, end);
  frame = requestAnimationFrame(step);
}

/// Holds a jump's landing while the rows it crossed mount and measure: each frame, `offset()` says
/// how far the target sits from where it should land (undefined while it is not mounted), and the
/// scroll moves by that much, until it holds for three frames or `frames` run out. Any input anywhere
/// in the page (a wheel, a press, a key: the reader scrolling, Find, Jump to Latest) or another scroll
/// on `node` ends it. A wheel over a rail that scrolls itself is not the reader's (railWheel.ts): the
/// rail moves, and the landing goes on.
export function settleScroll(
  node: HTMLElement,
  offset: () => number | undefined,
  frames: number,
  options: {
    explicit?: boolean;
    /// How far to scroll while `offset` has not measured yet (its row not drawn): the landing as the
    /// layout has it now. Its moves never count toward settling, so the settle runs on until the row
    /// is drawn and measured, or its frames run out.
    unmeasured?: () => number | undefined;
  } = {},
): void {
  const intent = userScrollIntent(node);
  if (intent.isHeld() && !options.explicit) return;
  stopScroll(node);
  if (typeof requestAnimationFrame !== "function") return;
  let frame = 0;
  let left = frames;
  let steady = 0;
  /// Whether `offset` has measured once: from then on its row's own place is the landing, and a
  /// frame it cannot measure (the row remounting under a prepend) moves nothing.
  let measured = false;
  const page = node.ownerDocument.defaultView ?? window;
  let unsubscribeIntent: (() => void) | undefined;
  const end = () => {
    cancelAnimationFrame(frame);
    for (const name of READER_INPUTS) page.removeEventListener(name, input, true);
    unsubscribeIntent?.();
    if (running.get(node) === end) running.delete(node);
  };
  const input = (event: Event) => {
    if (!railOwnsWheel(event)) end();
  };
  unsubscribeIntent = intent.subscribe(end);
  const step = () => {
    // A scroller with no layout (hidden, or a DOM without one) has nothing to measure.
    const clientHeight = node.clientHeight;
    const laidOut = clientHeight > 0;
    const by = laidOut ? offset() : undefined;
    if (by !== undefined) measured = true;
    // Read scrollHeight once if needed for either the unmeasured estimate or clamping.
    let scrollHeight: number | undefined;
    const readScrollHeight = () => (scrollHeight ??= node.scrollHeight);
    // Only before the row is first measured, and only in a scroller with layout to scroll in.
    const estimate =
      laidOut && by === undefined && !measured && readScrollHeight() > clientHeight
        ? options.unmeasured?.()
        : undefined;
    const move = by ?? estimate;
    if (move !== undefined && Number.isFinite(move)) {
      const currentTop = node.scrollTop;
      const max = Math.max(0, readScrollHeight() - clientHeight);
      const to = Math.max(0, Math.min(max, currentTop + move));
      if (Math.abs(to - currentTop) > 0.5) {
        writeScrollTop(node, to, "glide");
        announceScroll(node);
        steady = 0;
      } else if (by !== undefined) steady += 1;
    }
    left -= 1;
    if (steady >= 3 || left <= 0) end();
    else frame = requestAnimationFrame(step);
  };
  // Captured on the window: added during the input that started the jump, it does not see that one.
  for (const name of READER_INPUTS) page.addEventListener(name, input, { capture: true, passive: true });
  running.set(node, end);
  frame = requestAnimationFrame(step);
}

/// The landing highlight: the bubble's background starts at `--acpmux-landing-highlight` and eases
/// back to its own over HIGHLIGHT_MS. None under Reduce Motion.
export function highlightBubble(bubble: HTMLElement | null | undefined): void {
  if (!bubble || typeof bubble.animate !== "function" || reducedMotion()) return;
  const style = getComputedStyle(bubble);
  const highlight = style.getPropertyValue("--acpmux-landing-highlight").trim();
  if (!highlight) return;
  for (const animation of bubble.getAnimations?.() ?? []) if (animation.id === "acpmux-landing") animation.cancel();
  const animation = bubble.animate(
    [
      { backgroundColor: highlight },
      { backgroundColor: highlight, offset: 0.35 },
      { backgroundColor: style.backgroundColor },
    ],
    { duration: HIGHLIGHT_MS, easing: HIGHLIGHT_EASING },
  );
  animation.id = "acpmux-landing";
}

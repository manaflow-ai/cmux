import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { railOwnsWheel } from "../threadMinimap/railWheel";

/// Automatic transcript motion yields for one second after the last manual input.
export const USER_SCROLL_INTENT_MS = 1000;
const SCROLL_KEYS = new Set([
  "ArrowDown",
  "ArrowUp",
  "ArrowLeft",
  "ArrowRight",
  "PageDown",
  "PageUp",
  "Home",
  "End",
  " ",
  "Spacebar",
]);
/// What a press on is a click rather than the start of a drag or a scroll.
const CONTROLS =
  "button, a[href], input, textarea, select, summary, label, [role=button], [role=menuitem], [contenteditable=true], [contenteditable='']";
/// How far a press travels before it is a drag (a selection pulling the view, the scrollbar's thumb)
/// rather than a click that shook a little.
const PRESS_SLOP_PX = 4;
const PRESS_SLOP_SQ = PRESS_SLOP_PX * PRESS_SLOP_PX;
const KEY_INPUT_CONTROLS = "input, textarea, select, [contenteditable=true]";
const CAPTURE_PASSIVE = { capture: true, passive: true } as const;
/// What an input is: one that scrolls (a wheel, a touch moving, a scroll key, a drag, a press on the
/// scrollbar), a press on the rows that has not moved yet, or one that leaves that as it was (a
/// release, a press moving within its slop).
type Input = "scroll" | "press" | "same";
type Listener = (event?: Event) => void;
const states = new WeakMap<HTMLElement, ReturnType<typeof createIntent>>();

function createIntent(doc?: Document) {
  let at = -Infinity;
  let generation = 0;
  let pressed = false;
  /// Whether the newest input scrolls (`Input`): a press on text holds automatic motion like any
  /// input, but moves nothing by itself.
  let scrolling = false;
  let scrollbar = false;
  const listeners = new Set<Listener>();
  let listenersSnapshot: Listener[] | null = null;
  const quietListeners = new Set<() => void>();
  let quietListenersSnapshot: (() => void)[] | null = null;
  const notifyListeners = (event?: Event) => {
    const size = listeners.size;
    if (size === 0) return;
    if (size === 1) {
      listeners.values().next().value!(event);
      return;
    }
    let snapshot = listenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(listeners);
      listenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (listeners.has(listener)) listener(event);
    }
  };
  const notifyQuietListeners = () => {
    const size = quietListeners.size;
    if (size === 0) return;
    if (size === 1) {
      quietListeners.values().next().value!();
      return;
    }
    let snapshot = quietListenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(quietListeners);
      quietListenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (quietListeners.has(listener)) listener();
    }
  };
  let quietTimer: ReturnType<typeof setTimeout> | undefined;
  let stopVisibility: (() => void) | undefined;
  const clearQuietTimer = () => {
    if (quietTimer !== undefined) {
      clearTimeout(quietTimer);
      quietTimer = undefined;
    }
  };
  const stopQuietWatch = () => {
    clearQuietTimer();
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const scheduleQuiet = (flushSync = false) => {
    if (pressed || quietListeners.size === 0 || at === -Infinity) {
      stopQuietWatch();
      return;
    }
    if (stopVisibility === undefined) {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden) {
          clearQuietTimer();
        } else {
          scheduleQuiet(true);
        }
      }, doc);
    }
    if (isPageHidden(doc)) {
      clearQuietTimer();
      return;
    }
    // Trailing deadline: `at` only advances on input, so an already-armed timer wakes early,
    // observes `performance.now() - at < USER_SCROLL_INTENT_MS`, and reschedules once for the remainder.
    if (quietTimer !== undefined) return;
    const remaining = USER_SCROLL_INTENT_MS - (performance.now() - at);
    if (flushSync && remaining <= 0) {
      stopQuietWatch();
      notifyQuietListeners();
      return;
    }
    quietTimer = setTimeout(
      () => {
        quietTimer = undefined;
        if (pressed || quietListeners.size === 0 || at === -Infinity) {
          stopQuietWatch();
          return;
        }
        if (isPageHidden(doc)) return;
        if (performance.now() - at < USER_SCROLL_INTENT_MS) {
          scheduleQuiet();
          return;
        }
        stopQuietWatch();
        notifyQuietListeners();
      },
      Math.max(1, Math.ceil(remaining)),
    );
  };
  return {
    isHeld: () => pressed || performance.now() - at < USER_SCROLL_INTENT_MS,
    /// Held by an input that scrolls: the reader moved the view by hand. A press on text that has not
    /// moved, or its release, holds the view but is no scroll (Jump up's idle mark, jumpUp.ts: a
    /// click to select while scrolled up must not read as the reader scrolling).
    scrolledByHand(): boolean {
      return scrolling && this.isHeld();
    },
    isScrollbarDragging: () => pressed && scrollbar,
    /// A pointer is held down on the scroller (a drag, on the rows or the scrollbar).
    isPressed: () => pressed,
    // An explicit request may start during the hold, but its continuations expire on later input.
    request: () => {
      const started = generation;
      return () => generation === started;
    },
    mark(event?: Event, input: Input = "scroll") {
      if (input !== "same") scrolling = input === "scroll";
      at = performance.now();
      generation += 1;
      scheduleQuiet();
      notifyListeners(event);
    },
    press(value: boolean, onScrollbar = false) {
      pressed = value;
      scrollbar = value && onScrollbar;
      scheduleQuiet();
    },
    /// A drag that ended without its pointerup (no buttons on the next move, or the window lost
    /// focus): the quiet interval starts now, as at a release. Not new input, so explicit
    /// requests made since the drag stay valid.
    release() {
      pressed = false;
      scrollbar = false;
      at = performance.now();
      scheduleQuiet();
    },
    subscribe(listener: Listener) {
      listeners.add(listener);
      listenersSnapshot = null;
      return () => {
        if (listeners.delete(listener)) listenersSnapshot = null;
      };
    },
    subscribeQuiet(listener: () => void) {
      quietListeners.add(listener);
      quietListenersSnapshot = null;
      scheduleQuiet();
      return () => {
        if (quietListeners.delete(listener)) quietListenersSnapshot = null;
        if (quietListeners.size === 0) stopQuietWatch();
      };
    },
    reset() {
      this.mark();
      at = -Infinity;
      pressed = false;
      scrollbar = false;
      stopQuietWatch();
    },
  };
}

/// One stable signal per scroller. Reading it allocates nothing per token or frame.
export function userScrollIntent(node: HTMLElement) {
  let state = states.get(node);
  if (!state) {
    state = createIntent(node.ownerDocument);
    states.set(node, state);
  }
  return state;
}

/// Capture input before row handlers can commit layout. Quiet subscribers share one expiry timer.
/// Pointer/touch holds outlast one second while dragging; release starts the quiet interval.
export function attachUserScrollIntent(node: HTMLElement): () => void {
  const intent = userScrollIntent(node);
  const page = node.ownerDocument;
  let pressed = false;
  // A wheel over a rail that scrolls itself moves the rail, not the transcript (railWheel.ts).
  const mark = (event: Event, input?: Input) => {
    if (!railOwnsWheel(event)) intent.mark(event, input);
  };
  /// Where the press began, for its slop (`PRESS_SLOP_PX`); NaN once it moved past it.
  let pressX = Number.NaN;
  let pressY = Number.NaN;
  const down = (event: Event) => {
    // A press on a control (Reply, a disclosure, a link) is a click, not a scroll: what it opens
    // may still be followed into view. A press on text or the scrollbar is scroll input.
    if ((event.target as Element | null)?.closest?.(CONTROLS)) return;
    pressed = true;
    const pointer = event as PointerEvent;
    // The transcript reserves a real scrollbar lane. A text or touch drag keeps row anchoring.
    let onScrollbar = false;
    if (
      event.type === "pointerdown" &&
      pointer.pointerType !== "touch" &&
      event.target === node &&
      node.offsetWidth > node.clientWidth
    ) {
      const box = node.getBoundingClientRect();
      const scale = node.offsetWidth > 0 ? box.width / node.offsetWidth : 1;
      const x = (pointer.clientX - box.left) / scale;
      onScrollbar = x >= node.clientLeft + node.clientWidth && x <= node.offsetWidth;
    }
    intent.press(true, onScrollbar);
    if (onScrollbar) {
      pressX = Number.NaN;
      pressY = Number.NaN;
    } else {
      const point = (event as TouchEvent).touches?.[0] ?? (event as PointerEvent);
      if (typeof point.clientX === "number" && typeof point.clientY === "number") {
        pressX = point.clientX;
        pressY = point.clientY;
      } else {
        pressX = Number.NaN;
        pressY = Number.NaN;
      }
    }
    mark(event, onScrollbar || Number.isNaN(pressX) ? "scroll" : "press");
  };
  const move = (event: Event) => {
    if (!pressed) return;
    // A scrollbar drag can leave the window without a pointerup. The next pointermove reports
    // buttons=0; clear the drag before ordinary hovering can keep invalidating motion.
    if ((event as PointerEvent).buttons === 0) {
      pressed = false;
      pressX = Number.NaN;
      pressY = Number.NaN;
      intent.release();
      return;
    }
    if (!Number.isNaN(pressX)) {
      const point = (event as TouchEvent).touches?.[0] ?? (event as PointerEvent);
      if (typeof point.clientX === "number" && typeof point.clientY === "number") {
        const dx = point.clientX - pressX;
        const dy = point.clientY - pressY;
        if (dx * dx + dy * dy > PRESS_SLOP_SQ) {
          pressX = Number.NaN;
          pressY = Number.NaN;
        }
      }
    }
    mark(event, Number.isNaN(pressX) ? "scroll" : "same");
  };
  const up = (event: Event) => {
    if (!pressed) return;
    pressed = false;
    intent.press(false);
    mark(event, "same");
  };
  const blur = () => {
    if (!pressed) return;
    pressed = false;
    intent.release();
  };
  const key = (event: KeyboardEvent) => {
    const target = event.target as HTMLElement | null;
    if (!SCROLL_KEYS.has(event.key) || target?.closest?.(KEY_INPUT_CONTROLS)) return;
    // Scroll keys in another pane/composer do not take this transcript away from its reader.
    if (!node.contains(target) && target !== page.body) return;
    mark(event);
  };
  node.addEventListener("wheel", mark, CAPTURE_PASSIVE);
  node.addEventListener("pointerdown", down, CAPTURE_PASSIVE);
  node.addEventListener("touchstart", down, CAPTURE_PASSIVE);
  node.addEventListener("touchmove", mark, CAPTURE_PASSIVE);
  page.addEventListener("pointermove", move, CAPTURE_PASSIVE);
  page.addEventListener("pointerup", up, true);
  page.addEventListener("pointercancel", up, true);
  page.addEventListener("lostpointercapture", up, true);
  page.addEventListener("touchend", up, CAPTURE_PASSIVE);
  page.addEventListener("touchcancel", up, CAPTURE_PASSIVE);
  page.defaultView?.addEventListener("blur", blur, true);
  page.addEventListener("keydown", key, true);
  return () => {
    node.removeEventListener("wheel", mark, true);
    node.removeEventListener("pointerdown", down, true);
    node.removeEventListener("touchstart", down, true);
    node.removeEventListener("touchmove", mark, true);
    page.removeEventListener("pointermove", move, true);
    page.removeEventListener("pointerup", up, true);
    page.removeEventListener("pointercancel", up, true);
    page.removeEventListener("lostpointercapture", up, true);
    page.removeEventListener("touchend", up, true);
    page.removeEventListener("touchcancel", up, true);
    page.defaultView?.removeEventListener("blur", blur, true);
    page.removeEventListener("keydown", key, true);
    intent.reset();
  };
}

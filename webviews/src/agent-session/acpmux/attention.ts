// Whether the reader is at the chat: the page shows and their hand moved on it lately (Leo,
// 2026-11-11: "if someone steps away from the computer for a bit, that doesn't mean they're
// necessarily watching it, right? Like if they didn't move the mouse at all, then it's like, well,
// they didn't see it. There's that activity sort of model there.").
//
// The pane tells acpmux it shows its chat only while the reader is here (direct.ts `syncView`), so
// a turn that ends while they are away is unread (acpmux hub/seen.rs), and coming back by hand is
// seeing it: "New since you looked" goes after the last record they were here for, and Jump up
// takes them there. Chat apps mark a channel read while it is open in a focused window; this asks
// for a hand on it, since a window left open on a chat says nothing about whether anyone read it.
//
// One record per page: an input moves `lastInputAt` and nothing else; a single timer, armed once
// per away/back change and re-armed only when it fires early, turns the reader away. No work per
// pointer move beyond comparing its point and a store. It listens only while something subscribes: a page with no chat
// client (a guest's fed transcript) keeps no listener, and the last client's dispose removes them.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// How long without a pointer move, wheel, key or focus on the page before the reader counts as
/// away. Long enough to read a reply without touching anything; short enough that stepping away
/// leaves what came after unread.
export const ATTENTION_IDLE_MS = 2 * 60_000;

/// The inputs that say a hand is on the page; a pointer move only where the pointer moved (`pointer`).
const INPUTS = ["pointermove", "pointerdown", "wheel", "keydown", "touchstart"] as const;
const CAPTURE_PASSIVE: AddEventListenerOptions = { capture: true, passive: true };
const CAPTURE_ONLY: EventListenerOptions = { capture: true };
const EMPTY_EVENT = {} as Partial<PointerEvent>;
const DEFAULT_TIMERS = {
  // timeout: reader attention idle timer; hibernates while hidden.
  set: (fn: () => void, ms: number) => setTimeout(fn, ms),
  clear: (id: unknown) => clearTimeout(id as ReturnType<typeof setTimeout>),
};

/// Whether a reader whose last input was at `lastInputAt` is still here at `now`.
export function presentAt(lastInputAt: number, now: number, idleMs = ATTENTION_IDLE_MS): boolean {
  return now - lastInputAt < idleMs;
}

export type Attention = {
  /// The reader's hand was on the page within the idle time.
  present(): boolean;
  /// An input this page's own listeners do not see: the reader showed the page (switched to its
  /// tab or workspace) or picked a chat in it.
  touch(): void;
  /// Called when `present()` changes, either way.
  subscribe(listener: () => void): () => void;
  dispose(): void;
};

type AttentionTarget = Pick<Window, "addEventListener" | "removeEventListener"> & {
  document?: Document;
};

/// Watches `target` for input while it has a subscriber; with none it says the reader is here and
/// listens to nothing. `now` and the timers are the page's unless a test passes its own.
export function createAttention(
  target: AttentionTarget,
  idleMs = ATTENTION_IDLE_MS,
  now: () => number = Date.now,
  timers: { set: (fn: () => void, ms: number) => unknown; clear: (id: unknown) => void } = DEFAULT_TIMERS,
): Attention {
  const doc = target.document;
  let lastInputAt = now();
  let here = true;
  let timer: unknown;
  let attached = false;
  let stopVisibility: (() => void) | undefined;
  const listeners = new Set<() => void>();
  let listenersSnapshot: (() => void)[] | null = null;
  const changed = () => {
    if (listeners.size === 0) return;
    if (listeners.size === 1) {
      listeners.values().next().value!();
      return;
    }
    if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
    const snapshot = listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  };
  const clearTimer = () => {
    if (timer !== undefined) {
      timers.clear(timer);
      timer = undefined;
    }
  };
  const arm = (ms: number) => {
    if (timer !== undefined || (doc && isPageHidden(doc))) return;
    timer = timers.set(check, Math.max(0, ms));
  };
  // The timer runs once per idle time at most: inputs since it was armed only push the next check out.
  function check(): void {
    timer = undefined;
    if (doc && isPageHidden(doc)) return;
    const left = lastInputAt + idleMs - now();
    if (left > 0) return arm(left);
    if (!here) return;
    here = false;
    changed();
  }
  // Where the mouse last was, in the page and on the screen. Chromium sends a trusted pointermove
  // when content moves under a still pointer, to update hover: at the same page point after a layout
  // or scroll (every 30 to 40 s on a working chat), at the same screen point when the pane itself
  // moves. That is no hand, and counting it kept a chat left on screen from ever going away. Only
  // the mouse hovers: a touch or pen counts every time and leaves the mouse's point alone.
  let clientX = NaN;
  let clientY = NaN;
  let screenX = NaN;
  let screenY = NaN;
  const pointer = (event?: Event) => {
    const e = (event ?? EMPTY_EVENT) as Partial<PointerEvent>;
    if (e.pointerType !== undefined && e.pointerType !== "" && e.pointerType !== "mouse") return input();
    const inPage = e.clientX === clientX && e.clientY === clientY;
    const onScreen = e.screenX === screenX && e.screenY === screenY && (screenX !== 0 || screenY !== 0);
    clientX = e.clientX ?? NaN;
    clientY = e.clientY ?? NaN;
    screenX = e.screenX ?? NaN;
    screenY = e.screenY ?? NaN;
    if (e.type !== "pointermove" || !(inPage || onScreen)) input();
  };
  const input = () => {
    lastInputAt = now();
    if (timer === undefined) arm(idleMs);
    if (here) return;
    here = true;
    changed();
  };
  const blur = () => {
    if (!here) return;
    here = false;
    changed();
  };
  const listen = (name: (typeof INPUTS)[number]) =>
    name === "pointermove" || name === "pointerdown" ? pointer : input;
  const attachListeners = () => {
    if (attached) return;
    attached = true;
    for (let i = 0; i < INPUTS.length; i += 1) {
      const name = INPUTS[i]!;
      target.addEventListener(name, listen(name), CAPTURE_PASSIVE);
    }
    target.addEventListener("focus", input);
    target.addEventListener("blur", blur);
  };
  const detachListeners = () => {
    if (!attached) return;
    attached = false;
    for (let i = 0; i < INPUTS.length; i += 1) {
      const name = INPUTS[i]!;
      target.removeEventListener(name, listen(name), CAPTURE_ONLY);
    }
    target.removeEventListener("focus", input);
    target.removeEventListener("blur", blur);
  };
  const start = () => {
    // Watching starts with a reader here: whoever opened the chat did it by hand.
    const startNow = now();
    lastInputAt = startNow;
    here = true;
    clientX = clientY = screenX = screenY = NaN;
    if (doc) {
      stopVisibility = onPageVisibilityChange((hidden) => {
        if (listeners.size === 0) return;
        if (hidden) {
          clearTimer();
          detachListeners();
        } else {
          attachListeners();
          const left = lastInputAt + idleMs - now();
          if (left <= 0) {
            if (here) {
              here = false;
              changed();
            }
          } else {
            arm(left);
          }
        }
      }, doc);
    }
    if (!doc || !isPageHidden(doc)) {
      attachListeners();
      arm(idleMs);
    }
  };
  const stop = () => {
    stopVisibility?.();
    stopVisibility = undefined;
    detachListeners();
    clearTimer();
    here = true;
  };
  return {
    present: () => here,
    touch: () => {
      if (listeners.size > 0) input();
    },
    subscribe(listener) {
      if (listeners.size === 0) start();
      listeners.add(listener);
      listenersSnapshot = null;
      return () => {
        if (!listeners.delete(listener)) return;
        listenersSnapshot = null;
        if (listeners.size > 0) return;
        stop();
      };
    },
    dispose() {
      if (listeners.size > 0) stop();
      listeners.clear();
      listenersSnapshot = null;
    },
  };
}

let page: { target: AttentionTarget; attention: Attention } | undefined;

/// The page's own attention, made on first use (and again for another window, as tests swap it);
/// none where there is no window (tests without a DOM, workers), where the reader counts as here.
export function pageAttention(): Attention | undefined {
  if (typeof window === "undefined" || typeof window.addEventListener !== "function") return undefined;
  if (page?.target !== window) page = { target: window, attention: createAttention(window) };
  return page.attention;
}

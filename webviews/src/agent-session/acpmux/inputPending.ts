import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// A key or pointer event within this long counts as input pending.
export const INPUT_RECENT_MS = 50;
const INPUT_EVENTS = ["keydown", "pointerdown", "compositionupdate", "beforeinput"] as const;
let lastInputAt = Number.NEGATIVE_INFINITY;
const installedWindows = new WeakSet<Window>();

/// Whether a key or pointer event waits for the main thread (Chromium's `isInputPending`) or one ran
/// under `INPUT_RECENT_MS` ago. Work that could wait a frame checks it so input goes first.
/// WebKit (the app's own engine) has no `isInputPending`. With only that check this answered false
/// there, so a streamed chunk's synchronous transcript pass ran ahead of every typed character:
/// WebKit composer typing under a stream measured p95 57 ms, p99 114 ms (L1), against Chromium's 17 / 20.
export function inputPending(now = performance.now()): boolean {
  listenForInput();
  const scheduling = (globalThis.navigator as { scheduling?: { isInputPending?: () => boolean } } | undefined)
    ?.scheduling;
  try {
    if (scheduling?.isInputPending?.() === true) return true;
  } catch {
    // An engine whose isInputPending throws counts on the recent-input listeners below.
  }
  return now - lastInputAt < INPUT_RECENT_MS;
}

/// The recent-input listeners: passive, capture-phase, one set per page for its life, hibernated while hidden.
export function listenForInput(): void {
  if (typeof window === "undefined" || typeof window.addEventListener !== "function") return;
  const view = window;
  if (installedWindows.has(view)) return;
  installedWindows.add(view);
  const doc = view.document;
  let attached = false;
  const note = () => {
    lastInputAt = performance.now();
  };
  const attach = () => {
    if (attached) return;
    attached = true;
    for (let i = 0; i < INPUT_EVENTS.length; i += 1) {
      view.addEventListener(INPUT_EVENTS[i]!, note, { capture: true, passive: true });
    }
  };
  const detach = () => {
    lastInputAt = Number.NEGATIVE_INFINITY;
    if (!attached) return;
    attached = false;
    for (let i = 0; i < INPUT_EVENTS.length; i += 1) {
      view.removeEventListener(INPUT_EVENTS[i]!, note, true);
    }
  };
  if (!isPageHidden(doc)) attach();
  onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
}

// Listening from load, so the first key before any check already counts.
listenForInput();

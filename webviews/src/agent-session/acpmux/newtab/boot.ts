// Synchronous prerendered New Tab boot script (CMUX-2279).
// Bundled into standalone external `nt-boot.js` (CSP script-src 'self', zero inline script) and
// executed right after `#nt-boot` in `index.html`, before deferred `pane.js` parses or runs.
//
// On chat tabs (no `window.__cmuxNewTabContext`), this exits immediately (<0.1ms) leaving `#nt-boot`
// hidden with zero overhead. On minimal New Tab pages, it reveals `#nt-boot`, focuses `#nt-boot-input`
// immediately so `PageInputReadiness` sees focus at t~0ms, posts early boot paint + `newTab.inputReady`,
// and records typing, selection, IME composition, and queued Enter submits for atomic handoff once
// `NewTabScreen` hydrates.
import { blurRoute, focusRoute } from "../../../ui/focusRoute";
import {
  isNewTabAutoFocusSuppressed,
  NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT,
  registerEarlyNewTabFocusWatch,
  setNewTabAutoFocusSuppressed,
} from "./autoFocusSuppression";

export type NewTabBootPendingSubmit = {
  cmd: boolean;
  alt: boolean;
};

export type NewTabBootState = {
  value: string;
  selectionStart: number;
  selectionEnd: number;
  selectionDirection: "forward" | "backward" | "none";
  composing: boolean;
  pendingSubmit: NewTabBootPendingSubmit | null;
  touched: boolean;
  focused: boolean;
  focusSuppressed: boolean;
};

export type NewTabBootHandle = {
  readonly element: HTMLElement;
  readonly input: HTMLTextAreaElement;
  readonly composing: boolean;
  readonly pendingSubmit: NewTabBootPendingSubmit | null;
  readonly touched: boolean;
  readonly inputReadyToken: string | null;
  readonly bootPainted: boolean;
  readonly consumed: boolean;
  readonly focusSuppressed: boolean;
  readState(): NewTabBootState;
  suppressFocus(): void;
  onCompositionEnd(fn: () => void): () => void;
  consume(): NewTabBootState;
};

type BootNewTabContext = {
  template?: string;
  layout?: string;
  history?: boolean;
  app?: unknown;
  clock?: unknown;
  focusesField?: boolean;
  parked?: boolean;
  inputToken?: string;
  location?: string;
  placeholder?: string;
};

type BootWindow = Window & {
  __cmuxAppLanguage?: string | null;
  __cmuxNewTabContext?: BootNewTabContext;
  __cmuxNewTabBoot?: NewTabBootHandle;
  __cmuxPageParked?: boolean;
  webkit?: {
    messageHandlers?: {
      cmuxPage?: { postMessage(message: unknown): unknown };
      agentSession?: { postMessage(message: unknown): unknown };
    };
  };
};

// Keep in sync with `templates.ts` (`NEW_TAB_TEMPLATES` minus `"classic"`): retired templates and
// `"terminal"` all render the Minimal single-composer `NewTabScreen`.
const MINIMAL_TEMPLATES = new Set(["minimal", "cards", "default", "composer", "threads", "console", "terminal"]);
const INPUT_READY_FALLBACK_MS = 300;
const EARLY_CALL_ID_BASE = 1_500_000_000;
let nextEarlyCallId = EARLY_CALL_ID_BASE;

function isMinimalBootContext(ctx: BootNewTabContext | undefined): ctx is BootNewTabContext {
  if (!ctx || typeof ctx !== "object") return false;
  if (ctx.history || ctx.app || ctx.clock || ctx.focusesField === false || ctx.parked === true) return false;
  if (typeof ctx.template === "string" && ctx.template.length > 0) return MINIMAL_TEMPLATES.has(ctx.template);
  return ctx.layout !== "a";
}

function postEarlyNative(win: BootWindow, method: string, params: Record<string, unknown>): boolean {
  const handlers = win.webkit?.messageHandlers;
  if (handlers?.cmuxPage) {
    void Promise.resolve(
      handlers.cmuxPage.postMessage({
        t: "call",
        id: nextEarlyCallId++,
        op: `cmux.agent.${method}`,
        params,
      }),
    ).catch(() => undefined);
    return true;
  }
  if (handlers?.agentSession) {
    void Promise.resolve(
      handlers.agentSession.postMessage({
        id: `nt-boot-${nextEarlyCallId++}`,
        method,
        params,
      }),
    ).catch(() => undefined);
    return true;
  }
  return false;
}

function normalizeDirection(value: string | null | undefined): "forward" | "backward" | "none" {
  if (value === "forward" || value === "backward" || value === "none") return value;
  return "none";
}

/**
 * Activates the prerendered `#nt-boot` overlay when `window.__cmuxNewTabContext` describes a minimal
 * New Tab page. Returns the active handle, or `undefined` when left hidden (chat tabs, parked spares,
 * non-minimal templates).
 */
export function initNewTabBoot(doc: Document = document, win: Window = window): NewTabBootHandle | undefined {
  const bootWin = win as BootWindow;
  const ctx = bootWin.__cmuxNewTabContext;
  if (!ctx || typeof ctx !== "object" || ctx.parked === true || bootWin.__cmuxPageParked === true) return undefined;

  // Even on non-minimal New Tab templates (where `#nt-boot` stays hidden), record a window blur or
  // host suppress event that arrives before deferred `pane.js` / lazy React finishes loading.
  // Cleaned up once React mounts (`clearEarlyNewTabFocusWatch`) so later chat tabs never retain it.
  if (!isMinimalBootContext(ctx)) {
    if (!ctx.history && ctx.focusesField !== false) {
      const onEarlySuppress = () => setNewTabAutoFocusSuppressed(win, true);
      const onEarlyFocus = () => setNewTabAutoFocusSuppressed(win, false);
      win.addEventListener(NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT, onEarlySuppress);
      win.addEventListener("blur", onEarlySuppress);
      win.addEventListener("focus", onEarlyFocus);
      registerEarlyNewTabFocusWatch(win, () => {
        win.removeEventListener(NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT, onEarlySuppress);
        win.removeEventListener("blur", onEarlySuppress);
        win.removeEventListener("focus", onEarlyFocus);
      });
    }
    return undefined;
  }

  const section = doc.getElementById("nt-boot");
  const input = doc.getElementById("nt-boot-input") as HTMLTextAreaElement | null;
  if (!section || !input) return undefined;

  if (typeof ctx.placeholder === "string" && ctx.placeholder.length > 0) {
    input.placeholder = ctx.placeholder;
  }
  if (typeof ctx.location === "string" && ctx.location.length > 0) {
    input.value = ctx.location;
  }

  const chosenLang = bootWin.__cmuxAppLanguage;
  const earlyLang =
    typeof chosenLang === "string" && chosenLang && chosenLang !== "system"
      ? chosenLang.replace(/_/g, "-")
      : win.navigator?.language?.replace(/_/g, "-");
  if (earlyLang && doc.documentElement.lang !== earlyLang) {
    doc.documentElement.lang = earlyLang;
  }

  section.hidden = false;
  doc.documentElement.dataset.ntBootActive = "1";

  let composing = false;
  let pendingSubmit: NewTabBootPendingSubmit | null = null;
  let touched = false;
  let inputReadyToken: string | null = null;
  let bootPainted = false;
  let consumed = false;
  let focusSuppressed = isNewTabAutoFocusSuppressed(win);
  let cancelInputReady = () => {};
  const compositionWaiters = new Set<() => void>();
  const cleanups: Array<() => void> = [];

  const syncHeight = () => {
    if (input.scrollHeight <= 0) return;
    input.style.height = "auto";
    input.style.height = `${input.scrollHeight}px`;
  };

  const onCompositionStart = () => {
    composing = true;
    touched = true;
  };
  const onCompositionUpdate = () => {
    composing = true;
  };
  const onCompositionEndEvent = () => {
    composing = false;
    if (compositionWaiters.size === 0) return;
    const waiters = Array.from(compositionWaiters);
    compositionWaiters.clear();
    // Wait one microtask so the browser commits composed text into `input.value` before handoff reads it.
    queueMicrotask(() => {
      if (consumed) return;
      for (const waiter of waiters) waiter();
    });
  };
  const onInput = () => {
    touched = true;
    syncHeight();
  };
  const onPaste = () => {
    touched = true;
  };
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey && !event.isComposing && event.keyCode !== 229 && !composing) {
      event.preventDefault();
      pendingSubmit = { cmd: event.metaKey || event.ctrlKey, alt: event.altKey };
      touched = true;
    }
  };

  input.addEventListener("compositionstart", onCompositionStart);
  input.addEventListener("compositionupdate", onCompositionUpdate);
  input.addEventListener("compositionend", onCompositionEndEvent);
  input.addEventListener("input", onInput);
  input.addEventListener("paste", onPaste);
  input.addEventListener("keydown", onKeyDown);

  cleanups.push(() => {
    input.removeEventListener("compositionstart", onCompositionStart);
    input.removeEventListener("compositionupdate", onCompositionUpdate);
    input.removeEventListener("compositionend", onCompositionEndEvent);
    input.removeEventListener("input", onInput);
    input.removeEventListener("paste", onPaste);
    input.removeEventListener("keydown", onKeyDown);
  });

  const suppressFocus = () => {
    focusSuppressed = true;
    setNewTabAutoFocusSuppressed(win, true);
    cancelInputReady();
    if (doc.activeElement === input) {
      blurRoute(input, "system", "new tab boot auto-focus suppressed");
    }
  };

  const onWindowBlur = () => {
    if (consumed) return;
    suppressFocus();
  };
  const onWindowFocus = () => {
    if (consumed) return;
    focusSuppressed = false;
    setNewTabAutoFocusSuppressed(win, false);
    const active = doc.activeElement;
    if (!active || active === doc.body) {
      focusRoute(input, "system", "prerendered new tab boot regained window focus", { preventScroll: true });
    }
  };

  win.addEventListener(NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT, suppressFocus);
  win.addEventListener("blur", onWindowBlur);
  win.addEventListener("focus", onWindowFocus);
  cleanups.push(() => {
    win.removeEventListener(NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT, suppressFocus);
    win.removeEventListener("blur", onWindowBlur);
    win.removeEventListener("focus", onWindowFocus);
  });

  // Focus synchronously so `PageInputReadiness` sees `focusin` on TEXTAREA at t~0ms, unless native
  // chrome (e.g. `NewTabOmnibarRow` on Cmd-L) already suppressed composer auto-focus.
  if (!focusSuppressed) {
    focusRoute(input, "system", "prerendered new tab boot input", { preventScroll: true });
    if (typeof ctx.location === "string" && ctx.location.length > 0) {
      input.select();
    }
  }

  // Send early `newTab.inputReady` as soon as the window has focus (mirroring `inputReady.ts`).
  if (!focusSuppressed && typeof ctx.inputToken === "string" && ctx.inputToken.length > 0) {
    const token = ctx.inputToken;
    let readySent = false;
    let readyTimer: ReturnType<typeof setTimeout> | undefined;
    const stopReady = () => {
      win.removeEventListener("focus", sendReady);
      if (readyTimer !== undefined) {
        clearTimeout(readyTimer);
        readyTimer = undefined;
      }
    };
    const sendReady = () => {
      if (readySent || consumed || focusSuppressed || isNewTabAutoFocusSuppressed(win)) {
        stopReady();
        return;
      }
      readySent = true;
      stopReady();
      if (postEarlyNative(bootWin, "newTab.inputReady", { token })) {
        inputReadyToken = token;
      }
    };
    cancelInputReady = () => {
      readySent = true;
      stopReady();
    };
    if (doc.hasFocus()) {
      sendReady();
    } else {
      win.addEventListener("focus", sendReady, { once: true });
      readyTimer = setTimeout(sendReady, INPUT_READY_FALLBACK_MS);
      cleanups.push(stopReady);
    }
  }

  // Reveal `#nt-boot` natively after one animation frame so cold opens drop `loadingView` immediately
  // without waiting for deferred `pane.js` to parse and mount React.
  const raf = typeof win.requestAnimationFrame === "function" ? win.requestAnimationFrame.bind(win) : undefined;
  if (raf) {
    const rafId = raf(() => {
      if (consumed) return;
      bootPainted = true;
      postEarlyNative(bootWin, "pane.painted", { newTabDrawn: true, boot: true });
    });
    if (typeof win.cancelAnimationFrame === "function") {
      cleanups.push(() => win.cancelAnimationFrame(rafId));
    }
  }

  const readState = (): NewTabBootState => {
    const suppressed = focusSuppressed || isNewTabAutoFocusSuppressed(win);
    return {
      value: input.value,
      selectionStart: input.selectionStart ?? input.value.length,
      selectionEnd: input.selectionEnd ?? input.value.length,
      selectionDirection: normalizeDirection(input.selectionDirection),
      composing,
      pendingSubmit: pendingSubmit ? { ...pendingSubmit } : null,
      touched,
      focused: !suppressed && doc.activeElement === input,
      focusSuppressed: suppressed,
    };
  };

  const handle: NewTabBootHandle = {
    element: section,
    input,
    get composing() {
      return composing;
    },
    get pendingSubmit() {
      return pendingSubmit ? { ...pendingSubmit } : null;
    },
    get touched() {
      return touched;
    },
    get inputReadyToken() {
      return inputReadyToken;
    },
    get bootPainted() {
      return bootPainted;
    },
    get consumed() {
      return consumed;
    },
    get focusSuppressed() {
      return focusSuppressed || isNewTabAutoFocusSuppressed(win);
    },
    readState,
    suppressFocus,
    onCompositionEnd(fn: () => void): () => void {
      if (consumed) return () => {};
      if (!composing) {
        let cancelled = false;
        queueMicrotask(() => {
          if (!cancelled && !consumed) fn();
        });
        return () => {
          cancelled = true;
        };
      }
      compositionWaiters.add(fn);
      return () => {
        compositionWaiters.delete(fn);
      };
    },
    consume(): NewTabBootState {
      const snapshot = readState();
      if (consumed) return snapshot;
      consumed = true;
      compositionWaiters.clear();
      for (const cleanup of cleanups.splice(0)) cleanup();
      delete doc.documentElement.dataset.ntBootActive;
      section.remove();
      if (bootWin.__cmuxNewTabBoot === handle) delete bootWin.__cmuxNewTabBoot;
      return snapshot;
    },
  };

  bootWin.__cmuxNewTabBoot = handle;
  return handle;
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  initNewTabBoot(document, window);
}

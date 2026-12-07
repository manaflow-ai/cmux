// Zero-loss, IME-safe handoff from the prerendered `#nt-boot` textarea (`boot.ts` / `nt-boot.js`)
// into the hydrated `NewTabScreen` `MarkdownField` (CMUX-2279).
//
// Deliberately imports ZERO React screens (`NewTabScreen` / `NewTabPage`) so `main.tsx` and
// `PaneBody.tsx` can check or dismiss `#nt-boot` without breaking `agent-pane-new-tab-lazy.test.ts`.
import { focusRoute } from "../../../ui/focusRoute";
import type { NewTabBootHandle, NewTabBootPendingSubmit, NewTabBootState } from "./boot";

export type BootHandoffTarget = {
  writeText(
    value: string,
    selectionStart: number,
    selectionEnd: number,
    selectionDirection?: "forward" | "backward" | "none",
  ): void;
  setSelection?(
    selectionStart: number,
    selectionEnd: number,
    selectionDirection?: "forward" | "backward" | "none",
  ): void;
  focus(): void;
  setCaret(offset: number): void;
  focused(): boolean;
};

export type BootHandoffSwapPlan = {
  /** Whether handoff will focus `target` and restore caret/selection (suppresses one-shot `selectAll()`). */
  willFocus: boolean;
  /** Whether the user modified `#nt-boot-input` so handoff will write into `target` and fire `onText`/`onTouch`. */
  willWrite: boolean;
};

export type BootHandoffCallbacks = {
  /** Called synchronously inside the swap task when the user typed or pasted into `#nt-boot-input`. */
  onText(value: string): void;
  /** Called synchronously when the user interacted with `#nt-boot-input`. */
  onTouch(): void;
  /** Called after the swap completes when the user pressed Enter before hydration. */
  onSubmit(pending: NewTabBootPendingSubmit, value: string): void;
  /** Called synchronously right before unmounting `#nt-boot` with what the swap will transfer. */
  onBeforeSwap?(state: NewTabBootState, plan: BootHandoffSwapPlan): void;
};

type BootWindow = Window & {
  __cmuxNewTabBoot?: NewTabBootHandle;
};

/** Returns the live prerendered boot handle if `#nt-boot` is still active on `win`. */
export function activeNewTabBoot(
  win: Window | null | undefined = typeof window !== "undefined" ? window : undefined,
): NewTabBootHandle | undefined {
  const handle = (win as BootWindow | undefined)?.__cmuxNewTabBoot;
  return handle && !handle.consumed ? handle : undefined;
}

/**
 * Dismisses `#nt-boot` and reveals `#root` when the page ends up rendering something other than
 * minimal `NewTabScreen` (e.g. a chat adoption, classic template, or host error). Safe to call
 * unconditionally — a no-op when `#nt-boot` is absent or already consumed.
 */
export function dismissNewTabBoot(
  doc: Document | undefined = typeof document !== "undefined" ? document : undefined,
  win: Window | null | undefined = doc?.defaultView ?? (typeof window !== "undefined" ? window : undefined),
): void {
  const boot = activeNewTabBoot(win);
  if (boot) {
    boot.consume();
    return;
  }
  if (!doc) return;
  delete doc.documentElement.dataset.ntBootActive;
  doc.getElementById("nt-boot")?.remove();
}

/** What the page knows, for when the prerendered `#nt-boot` has to go (App.tsx). */
export type NewTabBootLeave = {
  /** The page draws minimal `NewTabScreen`, which takes the boot's field over itself (`handOffNewTabBoot`). */
  rendersMinimalNewTab: boolean;
  /** The page shows what it is (firstPaint.ts `pageShowsWhatItIs`). */
  showsWhatItIs: boolean;
  /** The page knows what it is: a chat, a New Tab page or a host error (App.tsx `knowsWhatItIs`). */
  knowsWhatItIs: boolean;
  /** A chat is this page now: it left its New Tab context, or its New Tab context names a chat. */
  showsChat: boolean;
};

/**
 * Whether `#nt-boot` goes now. It is a New Tab page's centered composer, focused, over a hidden `#root`.
 * A page that turned out to be a chat waited for the chat to be read (`showsWhatItIs`) before it went,
 * so an existing chat's load showed the boot's field mid-page with the caret blinking in it until the
 * transcript came (Leo, 2026-12-06: "on loading agent chats, the center new tab page composer is there
 * for a while until the transcript properly loads"). A chat goes to its own loading view at once; a New
 * Tab page still settling (a quiet host error before the handshake) keeps the boot until it shows.
 */
export function newTabBootGoes(state: NewTabBootLeave): boolean {
  if (state.rendersMinimalNewTab) return false;
  return state.showsWhatItIs || (state.knowsWhatItIs && state.showsChat);
}

/**
 * Dismisses `#nt-boot` for a page that is not the minimal New Tab page; if its field held the focus,
 * `focusChat` gives it to the page's own composer (the chat's bottom one), never leaving it on nothing.
 */
export function leaveNewTabBoot(
  focusChat: () => void,
  doc: Document | undefined = typeof document !== "undefined" ? document : undefined,
  win: Window | null | undefined = doc?.defaultView ?? (typeof window !== "undefined" ? window : undefined),
): void {
  const boot = activeNewTabBoot(win);
  const focused = boot !== undefined && doc?.activeElement === boot.input;
  dismissNewTabBoot(doc, win);
  if (focused) focusChat();
}

/**
 * Performs an IME-safe, atomic single-task handoff from `#nt-boot` into `target`.
 *
 * - If the user is actively composing IME text in `#nt-boot-input`, defers the entire swap until
 *   `compositionend` (+ microtask so committed text lands in `textarea.value`) — never unmounting
 *   the textarea mid-composition.
 * - Otherwise executes synchronously in one JS task: snapshots value, exact selection offsets and
 *   direction, populates `MarkdownField` via `writeText`, unhides `#root` and removes `#nt-boot`
 *   atomically, restores focus without triggering `selectAll()`, fires `onTouch`, and runs any
 *   queued Enter submit.
 *
 * Returns a cancel function (no-op if already swapped) for React effect cleanup.
 */
export function handOffNewTabBoot(
  target: BootHandoffTarget,
  callbacks: BootHandoffCallbacks,
  win: Window | null | undefined = typeof window !== "undefined" ? window : undefined,
): () => void {
  const boot = activeNewTabBoot(win);
  if (!boot) return () => {};

  let cancelled = false;

  const performSwap = () => {
    if (cancelled || boot.consumed) return;
    // Snapshot and atomically unhide `#root` + remove `#nt-boot` in this single JS task.
    const state = boot.readState();
    const willFocus = state.focused || state.touched;
    const willWrite = state.touched;
    callbacks.onBeforeSwap?.(state, { willFocus, willWrite });
    // Only rewrite `MarkdownField` and mark user-edited when the user actually interacted with
    // `#nt-boot-input`; an untouched `ctx.location` (`Cmd+L`) keeps `MarkdownField`'s initial value
    // without triggering `edit()` or `touch()`.
    if (willWrite) {
      target.writeText(state.value, state.selectionStart, state.selectionEnd, state.selectionDirection);
      callbacks.onText(state.value);
    } else if (state.value.length === 0) {
      target.setCaret(0);
    }
    boot.consume();
    if (willFocus) {
      focusRoute(target, "person", "prerendered new tab boot handoff into hydrated field");
      // Re-apply exact selection after focus in case ProseMirror focus adjusted caret.
      if (willWrite) {
        target.writeText(state.value, state.selectionStart, state.selectionEnd, state.selectionDirection);
      } else if (state.value.length > 0) {
        if (target.setSelection) {
          target.setSelection(state.selectionStart, state.selectionEnd, state.selectionDirection);
        }
      } else {
        target.setCaret(0);
      }
    }
    if (state.touched) callbacks.onTouch();
    if (state.pendingSubmit) callbacks.onSubmit(state.pendingSubmit, state.value);
  };

  if (boot.composing) {
    const unsub = boot.onCompositionEnd(performSwap);
    return () => {
      cancelled = true;
      unsub();
    };
  }

  performSwap();
  return () => {
    cancelled = true;
  };
}

/**
 * Records in `sessionStorage` that this page document transitioned from New Tab to an actual chat
 * session (`__cmuxBecameChat`), matching `AgentPanePageHost.swift`'s document-start injection guard
 * so reloading an untouched New Tab keeps synchronous `window.__cmuxNewTabContext` injection while
 * reloading a tab that became a chat does not re-inject stale New Tab context.
 */
export function markDocumentBecameChat(
  win: Window | undefined = typeof window !== "undefined" ? window : undefined,
): void {
  try {
    win?.sessionStorage?.setItem("__cmuxBecameChat", "1");
  } catch {
    // Opaque or restricted origins may deny sessionStorage; safe to ignore.
  }
}

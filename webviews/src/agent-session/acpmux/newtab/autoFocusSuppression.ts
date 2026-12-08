// Shared window-level suppression state for New Tab composer auto-focus.
// Zero React imports so standalone `nt-boot.js` stays tiny and `agent-pane-new-tab-lazy.test.ts` stays green.

export const NEW_TAB_SUPPRESS_AUTO_FOCUS_EVENT = "acpmux-newtab-suppress-focus";

type AutoFocusWindow = Window & {
  __cmuxNewTabSuppressAutoFocus?: boolean;
  __cmuxNewTabEarlyFocusCleanup?: () => void;
};

export function isNewTabAutoFocusSuppressed(win: Window | null | undefined): boolean {
  return (win as AutoFocusWindow | null | undefined)?.__cmuxNewTabSuppressAutoFocus === true;
}

export function setNewTabAutoFocusSuppressed(win: Window | null | undefined, suppressed: boolean): void {
  if (!win) return;
  (win as AutoFocusWindow).__cmuxNewTabSuppressAutoFocus = suppressed;
}

export function registerEarlyNewTabFocusWatch(win: Window, cleanup: () => void): void {
  const autoWin = win as AutoFocusWindow;
  autoWin.__cmuxNewTabEarlyFocusCleanup?.();
  autoWin.__cmuxNewTabEarlyFocusCleanup = cleanup;
}

export function clearEarlyNewTabFocusWatch(win: Window | null | undefined): void {
  const autoWin = win as AutoFocusWindow | null | undefined;
  if (!autoWin?.__cmuxNewTabEarlyFocusCleanup) return;
  const cleanup = autoWin.__cmuxNewTabEarlyFocusCleanup;
  delete autoWin.__cmuxNewTabEarlyFocusCleanup;
  cleanup();
}

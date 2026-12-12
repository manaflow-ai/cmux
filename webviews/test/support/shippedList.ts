// Names the shipped list (VirtualTranscript's `TranscriptView`) for a test whose subject is a mechanism
// only that list has: its chase, its glides, its render inside the row observer's callback. The
// anchored list (src/agent-session/acpmux/list/) has none of them, so such a test has no meaning on it.
// The caller says in one line why the mechanism is the shipped list's, and what covers the outcome a
// reader sees on the anchored list.
//
// `list/listFlag.ts` reads `globalThis.localStorage`, which a jsdom test does not install by default:
// the window's storage is lent to it for as long as the list is named.

const FLAG = "cmux.acpmux.anchoredList";

/// Draws every transcript mounted from now on with the shipped list. Returns the restore: call it
/// after the test's last unmount.
export function drawShippedList(window: { localStorage: Storage }): () => void {
  const scope = globalThis as Record<string, unknown>;
  const had = "localStorage" in scope;
  const lent = scope.localStorage;
  if (lent !== window.localStorage) scope.localStorage = window.localStorage;
  const before = window.localStorage.getItem(FLAG);
  window.localStorage.setItem(FLAG, "0");
  return () => {
    if (before === null) window.localStorage.removeItem(FLAG);
    else window.localStorage.setItem(FLAG, before);
    if (!had) delete scope.localStorage;
    else scope.localStorage = lent;
  };
}

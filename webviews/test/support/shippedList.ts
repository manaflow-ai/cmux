// Names the shipped list (VirtualTranscript's `TranscriptView`) for a test whose subject is a mechanism
// only that list has: its chase, its glides, its render inside the row observer's callback. The
// anchored list (src/agent-session/acpmux/list/) has none of them, so such a test has no meaning on it.
// The caller says in one line why the mechanism is the shipped list's, and what covers the outcome a
// reader sees on the anchored list.
//
// `list/listFlag.ts` reads `globalThis.localStorage`, which a jsdom test does not install by default:
// the window's storage is lent to it for as long as the list is named.

const FLAG = "cmux.acpmux.anchoredList";
const TANSTACK_FLAG = "cmux.acpmux.tanstackVirtual";

type TranscriptList = "shipped" | "anchored";

/// Draws one of the two pre-TanStack transcript implementations. TanStack Virtual is the product
/// default now, so an anchored-list test must disable it explicitly instead of only setting the old
/// anchored-list flag.
function drawTranscriptList(window: { localStorage: Storage }, list: TranscriptList): () => void {
  const scope = globalThis as Record<string, unknown>;
  const had = "localStorage" in scope;
  const lent = scope.localStorage;
  if (lent !== window.localStorage) scope.localStorage = window.localStorage;
  const before = new Map([FLAG, TANSTACK_FLAG].map((key) => [key, window.localStorage.getItem(key)] as const));
  window.localStorage.setItem(FLAG, list === "anchored" ? "1" : "0");
  // Both named fixtures need to bypass the native TanStack renderer. The shipped fixture also uses
  // anchoredList=0, which is an older alias that disables TanStack, but keep this explicit for clarity.
  window.localStorage.setItem(TANSTACK_FLAG, "0");
  return () => {
    for (const [key, value] of before) {
      if (value === null) window.localStorage.removeItem(key);
      else window.localStorage.setItem(key, value);
    }
    if (!had) delete scope.localStorage;
    else scope.localStorage = lent;
  };
}

/// Draws every transcript mounted from now on with the shipped list. Returns the restore: call it
/// after the test's last unmount.
export function drawShippedList(window: { localStorage: Storage }): () => void {
  return drawTranscriptList(window, "shipped");
}

/// Draws the anchored list (`list/AnchoredList.tsx`) rather than TanStack Virtual or the shipped list.
export function drawAnchoredList(window: { localStorage: Storage }): () => void {
  return drawTranscriptList(window, "anchored");
}

// Transcript list switches:
// - TanStack Virtual chat scroller (`list/TanStackTranscript.tsx`) is on by default.
//   Disable with `#tanstackVirtual=0` or `localStorage["cmux.acpmux.tanstackVirtual"] = "0"`.
// - Anchored list (`list/AnchoredList.tsx`) is the fallback when TanStack Virtual is off.
//   Disable with `#anchoredList=0` or `localStorage["cmux.acpmux.anchoredList"] = "0"` to use VirtualTranscript.

const FLAG_KEY = "cmux.acpmux.anchoredList";
const TANSTACK_FLAG_KEY = "cmux.acpmux.tanstackVirtual";
const TANSTACK_DISABLED_RE = /(?:^|[#&])(?:tanstackVirtual=0|anchoredList=0)(?:&|$)/;
const ANCHORED_DISABLED_RE = /(?:^|[#&])anchoredList=0(?:&|$)/;

/** Whether the TanStack Virtual chat scroller (`list/TanStackTranscript.tsx`) draws the transcript. */
export function tanStackVirtualEnabled(): boolean {
  try {
    const hash = globalThis.location?.hash ?? "";
    if (hash.includes("=0") && TANSTACK_DISABLED_RE.test(hash)) return false;
    if (globalThis.localStorage?.getItem(FLAG_KEY) === "0") return false;
    return globalThis.localStorage?.getItem(TANSTACK_FLAG_KEY) !== "0";
  } catch {
    return true;
  }
}

/** Whether the anchored list (list/AnchoredList.tsx) draws the transcript instead of VirtualTranscript's TranscriptView. */
export function anchoredListEnabled(): boolean {
  try {
    const hash = globalThis.location?.hash ?? "";
    if (hash.includes("=0") && ANCHORED_DISABLED_RE.test(hash)) return false;
    return globalThis.localStorage?.getItem(FLAG_KEY) !== "0";
  } catch {
    return true;
  }
}

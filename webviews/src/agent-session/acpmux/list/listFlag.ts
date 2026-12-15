// Transcript list switches:
// - TanStack Virtual chat scroller (`list/TanStackTranscript.tsx`) is on by default.
//   Disable with `#tanstackVirtual=0` or `localStorage["cmux.acpmux.tanstackVirtual"] = "0"`.
// - Anchored list (`list/AnchoredList.tsx`) is the fallback when TanStack Virtual is off.
//   Disable with `#anchoredList=0` or `localStorage["cmux.acpmux.anchoredList"] = "0"` to use VirtualTranscript.

const FLAG_KEY = "cmux.acpmux.anchoredList";
const TANSTACK_FLAG_KEY = "cmux.acpmux.tanstackVirtual";

/** Whether the TanStack Virtual chat scroller (`list/TanStackTranscript.tsx`) draws the transcript. */
export function tanStackVirtualEnabled(): boolean {
  try {
    if (/(?:^|[#&])(?:tanstackVirtual=0|anchoredList=0)(?:&|$)/.test(globalThis.location?.hash ?? "")) return false;
    if (globalThis.localStorage?.getItem(FLAG_KEY) === "0") return false;
    return globalThis.localStorage?.getItem(TANSTACK_FLAG_KEY) !== "0";
  } catch {
    return true;
  }
}

/** Whether the anchored list (list/AnchoredList.tsx) draws the transcript instead of VirtualTranscript's TranscriptView. */
export function anchoredListEnabled(): boolean {
  try {
    if (/(?:^|[#&])anchoredList=0(?:&|$)/.test(globalThis.location?.hash ?? "")) return false;
    return globalThis.localStorage?.getItem(FLAG_KEY) !== "0";
  } catch {
    return true;
  }
}

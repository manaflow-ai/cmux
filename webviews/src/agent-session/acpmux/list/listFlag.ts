// The anchored list's switch (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, step 4): off by default.
// On with `#anchoredList=1` in the page's hash, or `localStorage["cmux.acpmux.anchoredList"] = "1"`.

const FLAG_KEY = "cmux.acpmux.anchoredList";

/** Whether the anchored list (list/AnchoredList.tsx) draws a live chat's transcript instead of VirtualTranscript. */
export function anchoredListEnabled(): boolean {
  try {
    if (/(?:^|[#&])anchoredList=1(?:&|$)/.test(globalThis.location?.hash ?? "")) return true;
    return globalThis.localStorage?.getItem(FLAG_KEY) === "1";
  } catch {
    return false;
  }
}

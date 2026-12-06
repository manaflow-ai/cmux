// The anchored list's switch (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, step 4): on by default.
// Off with `#anchoredList=0` in the page's hash, or `localStorage["cmux.acpmux.anchoredList"] = "0"`:
// the shipped list (VirtualTranscript's TranscriptView) draws then, for a comparison or a way back.

const FLAG_KEY = "cmux.acpmux.anchoredList";

/** Whether the anchored list (list/AnchoredList.tsx) draws the transcript instead of VirtualTranscript's TranscriptView. */
export function anchoredListEnabled(): boolean {
  try {
    if (/(?:^|[#&])anchoredList=0(?:&|$)/.test(globalThis.location?.hash ?? "")) return false;
    return globalThis.localStorage?.getItem(FLAG_KEY) !== "0";
  } catch {
    return true;
  }
}

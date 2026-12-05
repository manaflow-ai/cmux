// The anchored list's switch (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, step 4): off by default.
// On with `#anchoredList=1` in the page's hash, or `localStorage["cmux.acpmux.anchoredList"] = "1"`.
// `#anchoredList=0` and `"0"` name the shipped list (VirtualTranscript's TranscriptView), whatever the default.

const FLAG_KEY = "cmux.acpmux.anchoredList";

/** Whether the anchored list (list/AnchoredList.tsx) draws the transcript instead of VirtualTranscript's TranscriptView. */
export function anchoredListEnabled(): boolean {
  try {
    const hash = globalThis.location?.hash ?? "";
    if (/(?:^|[#&])anchoredList=0(?:&|$)/.test(hash)) return false;
    if (/(?:^|[#&])anchoredList=1(?:&|$)/.test(hash)) return true;
    return globalThis.localStorage?.getItem(FLAG_KEY) === "1";
  } catch {
    return false;
  }
}

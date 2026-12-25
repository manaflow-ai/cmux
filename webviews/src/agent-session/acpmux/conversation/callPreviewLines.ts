// The estimate needs only enough lines to fill the preview. Keep diff pieces separate, so
// opening a large call does not concatenate its entire patch or split it into thousands of lines.
type PreviewCall = {
  output?: string | null;
  diffs?: readonly { oldText?: string | null; newText?: string | null }[];
};

function* callTextParts(tool: PreviewCall): Iterable<string> {
  const diffs = tool.diffs;
  if (!diffs?.length) {
    yield tool.output ?? "";
    return;
  }
  for (const diff of diffs) {
    yield diff.oldText ?? "";
    yield diff.newText ?? "";
  }
}

/// The line count of a nonblank, opened call, capped at `limit`. A final newline ends
/// the last line. Closed calls do not read their output or diffs at all.
export function callPreviewLines(tool: PreviewCall, open: boolean, limit: number): number {
  if (!open || limit <= 0) return 0;
  let nonblank = false;
  let breaks = 0;
  let endsWithBreak = false;
  for (const part of callTextParts(tool)) {
    if (!part) continue;
    if (!nonblank) nonblank = /\S/.test(part);
    // Once we know the call fills its preview, neither the rest of this part nor subsequent
    // pieces can change the estimate. Keep looking for nonblank text in whitespace-only parts.
    for (let from = 0; breaks < limit;) {
      const at = part.indexOf("\n", from);
      if (at < 0) break;
      breaks++;
      from = at + 1;
    }
    if (nonblank && breaks >= limit) return limit;
    endsWithBreak = part.endsWith("\n");
  }
  return nonblank ? breaks + 1 - Number(endsWithBreak) : 0;
}

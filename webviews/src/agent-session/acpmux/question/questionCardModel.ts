import { type Option } from "./model";

/// The option whose preview shows: the first of `rows` (the hovered row, then the highlighted one)
/// that has a preview, else the first option with one. The Other row has none.
const FENCE_LINE_RE = /^\s*(`{3,}|~{3,})[^`~]*$/;
const EDGE_TRIM_RE = /^\n+|\s+$/g;

export function shownPreview(options: Option[], rows: (number | undefined)[]): Option | undefined {
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i];
    const option = row === undefined ? undefined : options[row];
    if (option?.preview) return option;
  }
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (option.preview) return option;
  }
  return undefined;
}

/// A preview's text as Claude Code draws it, Markdown in a monospace box: an agent often wraps its
/// mockup or code in a fence, which the box stands for, so the fence lines go (a fence and its info
/// string alone on a line, never a line with an inline code span) and the rest keeps every space
/// and line break (ASCII mockups line up only that way).
export function previewText(text: string): string {
  if (!text.includes("```") && !text.includes("~~~")) {
    return text.replace(EDGE_TRIM_RE, "");
  }
  const len = text.length;
  let out = "";
  let kept = false;
  let start = 0;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const line = text.slice(start, end);
    if (!FENCE_LINE_RE.test(line)) {
      out = kept ? `${out}\n${line}` : line;
      kept = true;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return out.replace(EDGE_TRIM_RE, "");
}

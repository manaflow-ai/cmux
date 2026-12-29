import { thoughtDuration, thoughtParts } from "./thoughts";

export { thoughtDuration, thoughtParts };

/// A long thought still streaming holds a viewport this tall: seven of its 20px lines, the 8.75rem
/// Codex gives a live reasoning trace. conversation.css caps `.is-live` at the same. With the Debug
/// choice "viewport" or "codex" a done thought folds once taller than this; by default ("every")
/// every done thought folds.
export const THOUGHT_LIVE_PX = 140;

/// What the row reads from the page; tests swap these.
import { isPageHidden } from "../../../ui/visibleInterval";

export const thoughtLayout = {
  /// The Debug choice `agentPane.debug.thoughtFoldThreshold`: by default ("every") every done
  /// thought folds. `data-thought-fold-threshold="viewport"` or `"codex"` brings back the older
  /// fold of long thoughts only, a short one in full after "Thought": once taller than Codex's
  /// seven lines (THOUGHT_LIVE_PX), the live viewport a long thought streamed in.
  threshold: (): ThoughtFoldThreshold => {
    const value = typeof document === "undefined" ? undefined : document.documentElement.dataset.thoughtFoldThreshold;
    return value === "viewport" || value === "codex" ? value : "every";
  },
  /// The Debug choice `agentPane.debug.thoughtHeader`: an opened thought reads "Thought for 12s"
  /// unless the app sets `data-thought-header="preview"`, "Thought" alone (#20948). Folded, it
  /// reads its words either way.
  header: (): ThoughtHeader =>
    typeof document !== "undefined" && document.documentElement.dataset.thoughtHeader === "preview"
      ? "preview"
      : "duration",
  height: (node: HTMLElement) => (isPageHidden(node.ownerDocument) ? 0 : node.getBoundingClientRect().height),
  /// The text's whole height, also while the live viewport clips it.
  contentHeight: (node: HTMLElement) => (isPageHidden(node.ownerDocument) ? 0 : node.scrollHeight),
  /// Whether the closed row's one line holds more than it shows: its words wrap past the line it is
  /// cut to (`-webkit-line-clamp`), or run past its end.
  cut: (node: HTMLElement) =>
    !isPageHidden(node.ownerDocument) &&
    (node.scrollHeight > node.clientHeight + 1 || node.scrollWidth > node.clientWidth + 1),
};

export type ThoughtHeader = "duration" | "preview";
export type ThoughtFoldThreshold = "every" | "viewport" | "codex";

/// The most of a thought's line its button gives as its name: short enough for a screen reader to
/// read (one unbroken line can be thousands of characters).
export const THOUGHT_LINE_CHARS = 240;

/// The row button's name when its line is longer than THOUGHT_LINE_CHARS: the line's start, cut with
/// an ellipsis. A shorter line names the button itself.
export function thoughtName(line: string): string | undefined {
  return line.length > THOUGHT_LINE_CHARS ? `${line.slice(0, THOUGHT_LINE_CHARS).trimEnd()}\u2026` : undefined;
}

/// A thought's row line and what opens under it (Leo, 2026-11-22: "what if instead of Thought blah
/// blah we simply... had the whole line be the line? then you expand and it simply shows you the
/// rest"). The line is the thought's own first line: a heading's words (`title`), else the text up
/// to its first break, as it draws in the whole text, so opening swaps no words. `rest` is every
/// line after it; `gap` says a blank line parted the two.
export type ThoughtHead = { line: string; title: boolean; rest: string; gap: boolean };

const LEADING_BLANK_LINE_RE = /^\s*\n/;
const META_SENTENCE_RE = /^[^.!?:]*[.!?:]\s+/;

export function thoughtHead(text: string): ThoughtHead {
  const len = text.length;
  let lineStart = 0;
  let first = "";
  let afterStart = len + 1;
  while (lineStart <= len) {
    const nl = text.indexOf("\n", lineStart);
    const lineEnd = nl < 0 ? len : nl;
    const line = text.slice(lineStart, lineEnd);
    if (line.trim()) {
      first = line;
      afterStart = nl < 0 ? len + 1 : nl + 1;
      break;
    }
    if (nl < 0) break;
    lineStart = nl + 1;
  }
  let gap = false;
  let rest = "";
  if (afterStart <= len) {
    const nextNl = text.indexOf("\n", afterStart);
    const nextLine = nextNl < 0 ? text.slice(afterStart) : text.slice(afterStart, nextNl);
    gap = !nextLine.trim();
    rest = text.slice(afterStart).replace(LEADING_BLANK_LINE_RE, "").trimEnd();
  }
  const parts = thoughtParts(first);
  const head = parts[0];
  if (head && "title" in head) {
    let inlineRest = "";
    if (parts.length > 1) {
      const trailing: string[] = [];
      for (let i = 1; i < parts.length; i += 1) {
        const part = parts[i]!;
        trailing.push("title" in part ? part.title : part.text);
      }
      inlineRest = trailing.join("\n").trim();
    }
    const combinedRest = inlineRest && rest ? `${inlineRest}\n${gap ? "\n" : ""}${rest}` : inlineRest || rest;
    return {
      line: unmeta(head.title),
      title: true,
      rest: combinedRest,
      gap: inlineRest ? false : gap && rest !== "",
    };
  }
  return { line: unmeta(first.trim()), title: false, rest, gap: gap && rest !== "" };
}

/// A summarized thought (Claude Code's `--thinking-display summarized`, written server side) can open
/// by narrating the thinking instead of saying it: "I'm checking the next thinking, and it reads
/// 'Already known....'" (Leo, 2026-11-25: "this is extremely strange"). The row line is never such
/// a meta line: it reads what the narration quotes, else the sentence after the narration's own.
const META_LEAD =
  /^(?:(?:now|so|ok(?:ay)?),?\s+)?(?:i['\u2019]?m|i am|i['\u2019]ll|i will|let me|i)\s+(?:now\s+)?(?:check(?:ing|s)?|read(?:ing|s)?|look(?:ing)? (?:at|over)|review(?:ing|s)?|summariz(?:e|ing)|go(?:ing)? (?:through|over)|process(?:ing)?)\s+(?:the\s+|this\s+|my\s+)?(?:next|previous|prior|latest|last|current|new|following|above)?\s*(?:chunk of\s+|block of\s+|piece of\s+|part of\s+)?(?:thinking|thoughts?|reasoning)\b/i;
const META_QUOTE = /\b(?:reads?|says?|is|goes)\s*:?\s*["'\u2018\u201c](.+?)["'\u2019\u201d]?\s*$/i;

export function unmeta(line: string): string {
  if (!META_LEAD.test(line)) return line;
  const quoted = META_QUOTE.exec(line)?.[1]?.trim();
  if (quoted) return quoted;
  const next = line.replace(META_SENTENCE_RE, "").trim();
  return next && next !== line ? next : line;
}

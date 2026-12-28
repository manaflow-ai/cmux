import { clipMessagePreview } from "./clipMessagePreview";

/// The message's first line of text as it reads, its spaces collapsed and its Markdown marks (a
/// heading's or quote's or list item's lead, emphasis, code ticks) dropped: the closed line's
/// preview. The same reading as incomingMessage.ts gives a received message (#23727).
const LINE_LEAD_RE = /^\s*(?:#{1,6}\s+|>\s*|[-*+]\s+(?:\[[ xX]\]\s+)?)/;
const EMPHASIS_OR_TICK_RE = /(\*\*|__|`)/g;

export function messagePreview(text: string): string {
  let start = 0;
  let line = "";
  while (start <= text.length) {
    const nl = text.indexOf("\n", start);
    const part = nl === -1 ? text.slice(start) : text.slice(start, nl);
    if (part.trim()) {
      line = part;
      break;
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  return clipMessagePreview(plainLine(line));
}

/// One line of Markdown as it reads, uncut: its heading's, quote's or list item's lead and its
/// emphasis and code ticks dropped.
export function plainLine(line: string): string {
  return line.replace(LINE_LEAD_RE, "").replace(EMPHASIS_OR_TICK_RE, "");
}

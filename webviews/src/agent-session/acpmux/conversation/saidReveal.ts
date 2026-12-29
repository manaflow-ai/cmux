import type { AcpmuxRow } from "../model";

/// The `revealTurn` value that opens a chat at a message the command palette's chats page found by
/// what was said in it (acpmux `chats/text.rs`, AgentChatsPalettePage.swift `saidReveal`):
/// `said:<prompt|answer>:<the query>`. The page has no id for that message (acpmux reads the
/// harness's own transcript, the pane its replay), so it looks for the newest row of that kind whose
/// text holds every word of the query, as acpmux matched it: any case and order, within one message.
export const SAID_REVEAL = "said:";

export type SaidReveal = { answer: boolean; words: string[] };

const WHITESPACE_RE = /\s/;

function isSpace(ch: string): boolean {
  const code = ch.charCodeAt(0);
  return code === 32 || (code >= 9 && code <= 13) || (code > 127 && WHITESPACE_RE.test(ch));
}

/// Text lowercased as acpmux folds it (`chats/search.rs` `fold_char`): a final sigma (`ς`) as `σ`,
/// so a Greek word acpmux matched is found in the row too.
const fold = (text: string): string => {
  const lower = text.toLowerCase();
  return lower.includes("ς") ? lower.replaceAll("ς", "σ") : lower;
};

/// The match a reveal names, or undefined for any other reveal.
export function revealedSaid(value: string): SaidReveal | undefined {
  if (!value.startsWith(SAID_REVEAL)) return undefined;
  const rest = value.slice(SAID_REVEAL.length);
  const colon = rest.indexOf(":");
  const role = rest.slice(0, colon);
  if (colon < 0 || (role !== "prompt" && role !== "answer")) return undefined;
  const folded = fold(rest.slice(colon + 1));
  const seen = new Set<string>();
  const words: string[] = [];
  const len = folded.length;
  let i = 0;
  while (i < len) {
    while (i < len && isSpace(folded[i]!)) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && !isSpace(folded[i]!)) i += 1;
    const word = folded.slice(start, i);
    if (!seen.has(word)) {
      seen.add(word);
      words.push(word);
    }
  }
  return words.length === 0 ? undefined : { answer: role === "answer", words };
}

/// The newest row of `rows` (oldest first) that is the match's kind (the person's prompt, or the
/// agent's reply text) and holds every word. A tool call splits a reply into several rows while
/// acpmux matched the whole answer, so when no one row holds every word, the newest row holding
/// most of them stands in. Empty when none holds any (history not loaded yet).
export function saidRows(rows: readonly AcpmuxRow[], said: SaidReveal): string[] {
  const kind = said.answer ? "assistant" : "user";
  const words = said.words;
  const wordCount = words.length;
  let bestId: string | undefined;
  let bestHeld = 0;
  for (let at = rows.length - 1; at >= 0; at -= 1) {
    const row = rows[at]!;
    if (row.kind !== kind || !row.text) continue;
    const text = fold(row.text);
    if (wordCount === 1) {
      if (text.includes(words[0]!)) return [row.id];
      continue;
    }
    let held = 0;
    for (let i = 0; i < wordCount; i += 1) {
      if (text.includes(words[i]!)) held += 1;
      else if (held + (wordCount - 1 - i) <= bestHeld) break;
    }
    if (held === wordCount) return [row.id];
    if (held > bestHeld) {
      bestHeld = held;
      bestId = row.id;
    }
  }
  return bestId !== undefined ? [bestId] : [];
}

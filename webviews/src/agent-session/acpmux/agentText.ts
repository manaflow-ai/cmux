// Whether pasted text reads as another agent's output: a handoff, receipt or status report with no
// sender format around it (ask-fa4c523fa8; Leo, 2026-11-06: "it should be automatically
// attributable, so it doesn't just pass off as one of my messages"). The same deterministic
// signals as acpmux's `agent_text.rs`, which marks the agent's view and the record: a `From NAME:`
// header, a `Trace-ID:` line, a generated-with or co-author footer, an agent session line, a review
// receipt, a batched message's `[message N of M] from` line, a `Handoff` heading or acpmux's own
// `Sent-by:` trailer. The composer reads them to keep such a paste as its own block
// (composer/pasteMarks.ts), and the bubble to name its sender (PromptText.tsx PasteChip) before acpmux's echo arrives, so nothing changes when it does.

/// The characters read from the start of a text: headers sit there.
export const HEAD_CHARS = 16 * 1024;
/// The characters read from its end: footers sit there.
export const TAIL_CHARS = 4 * 1024;

export type AgentText = {
  /// The sender a header or footer names (`From Codex:`, `Generated with [Codex]`).
  from?: string;
  /// Each signal found, at most once each.
  signals: string[];
};

const HEADER =
  /^\s*(?:\*\*)?(?:from|message from|reply from|handoff from|report from|update from)\s+([A-Za-z][\w .@/()-]{0,47}?)(?:\*\*)?\s*:(?:\*\*)?(?:\s|$)/i;
const TRACE_ID = /^\s*trace-id:\s*\S+/i;
// A footer line of its own (`🤖 Generated with [Codex](…)`), never prose that says it: only non-word
// characters (a mark, a dash) before it, as acpmux's agent_text.rs reads it. Rust's `\W` is
// Unicode; JS's is ASCII even with `u`, so the class names word characters of every script.
const GENERATED = /^[^\p{L}\p{M}\p{N}\p{Pc}]*generated (?:with|by) \[?([A-Za-z][\w .-]{0,31}?)\]?(?:\(|\s*$)/iu;
const CO_AUTHOR = /^\s*co-authored-by:\s*\S/i;
const SESSION_LINE = /^\s*(?:agent session|author-agent|agent-id):\s*\S/i;
const RECEIPT = /^\s*(?:review \([^)]{1,80}\)|verdict)\s*:\s*(?:ship|block)\b/i;
const BATCH_LINE = /^\s*\[message \d+ of \d+\] from (\S.{0,63})$/;
const HANDOFF = /^\s*#{1,4}\s*handoff\b/i;
// The trailer acpmux writes on a send between sessions (sent_by.rs): `Sent-by: HOST/SESSION ...`,
// read exactly as agent_text.rs reads it (at the line's start, its first word the sender).
const SENT_BY = /^Sent-by: (\S{1,64})(?:\s|$)/;
const SENT_BY_ANY = /^Sent-by: /;

/// First words of a `From X:` line a person writes, not a sender's name.
const NOT_NAMES = new Set([
  "now",
  "here",
  "there",
  "then",
  "today",
  "tomorrow",
  "yesterday",
  "the",
  "my",
  "your",
  "our",
  "this",
  "that",
  "these",
  "those",
  "what",
  "where",
  "me",
  "us",
  "him",
  "her",
  "them",
  "it",
  "a",
  "an",
  "time",
  "experience",
]);

// Single pure-ASCII multiline prefilter that matches a superset of every line any signal regex
// below can match. Scanning the whole region in one regex pass skips non-matching lines without
// splitting or running all 9 regexes per line.
const CANDIDATE_LINE =
  /(?:^|\n)(?:[ \t\r\v\f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]*(?:(?:\*\*)?(?:from|message from|reply from|handoff from|report from|update from)[ \t\r\v\f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]|trace-id:|co-authored-by:|(?:agent session|author-agent|agent-id):|review \(|verdict[ \t\r\v\f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]*:|\[message \d|#{1,4}[ \t\r\v\f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]*handoff\b)|Sent-by: )|generated (?:with|by) /gi;

function addSignal(found: AgentText, signal: string) {
  if (!found.signals.includes(signal)) found.signals.push(signal);
}

const WS_CHAR_RE = /\s/;

function firstWord(text: string): string {
  for (let i = 0; i < text.length; i += 1) {
    if (WS_CHAR_RE.test(text[i]!)) return text.slice(0, i);
  }
  return text;
}

function setFrom(found: AgentText, name: string) {
  if (found.from === undefined) found.from = name.trim();
}

function scanChunk(chunk: string, found: AgentText) {
  if (!chunk) return;
  CANDIDATE_LINE.lastIndex = 0;
  let lastLineEnd = -1;
  let match: RegExpExecArray | null;
  while ((match = CANDIDATE_LINE.exec(chunk)) !== null) {
    // If match starts on the `\n` separator before the line, advance past it to the line start.
    const pos = chunk.charCodeAt(match.index) === 10 ? match.index + 1 : match.index;
    const prevNl = chunk.lastIndexOf("\n", pos);
    const lineStart = prevNl < 0 ? 0 : prevNl + 1;
    const nextNl = chunk.indexOf("\n", pos);
    const lineEnd = nextNl < 0 ? chunk.length : nextNl;
    if (lineEnd > lastLineEnd) {
      scan(chunk.slice(lineStart, lineEnd), found);
      lastLineEnd = lineEnd;
    }
    // Advance past this line (leaving the `\n` at `lineEnd` available for the next `(?:^|\n)` match).
    if (CANDIDATE_LINE.lastIndex < lineEnd) CANDIDATE_LINE.lastIndex = lineEnd;
  }
}

/// The signals in `text`, reading only its head and tail, so a megabyte paste costs what a page does.
export function agentText(text: string): AgentText {
  const found: AgentText = { signals: [] };
  if (text.length > HEAD_CHARS + TAIL_CHARS) {
    scanChunk(text.slice(0, HEAD_CHARS), found);
    // The tail from its first whole line on.
    const nl = text.indexOf("\n", text.length - TAIL_CHARS);
    if (nl >= 0 && nl + 1 < text.length) {
      scanChunk(text.slice(nl + 1), found);
    }
  } else {
    scanChunk(text, found);
  }
  return found;
}

function scan(line: string, found: AgentText) {
  const header = HEADER.exec(line)?.[1]?.trim();
  if (header) {
    const lower = header.toLowerCase();
    if (!NOT_NAMES.has(firstWord(lower)) && !NOT_NAMES.has(lower)) {
      addSignal(found, "header");
      setFrom(found, header);
    }
  }
  if (TRACE_ID.test(line)) addSignal(found, "trace");
  const generated = GENERATED.exec(line)?.[1];
  if (generated) {
    addSignal(found, "generated");
    setFrom(found, generated);
  }
  if (CO_AUTHOR.test(line)) addSignal(found, "coauthor");
  if (SESSION_LINE.test(line)) addSignal(found, "session");
  if (RECEIPT.test(line)) addSignal(found, "receipt");
  const batch = BATCH_LINE.exec(line)?.[1];
  if (batch) {
    addSignal(found, "relayed");
    setFrom(found, batch);
  }
  if (HANDOFF.test(line)) addSignal(found, "handoff");
  if (SENT_BY_ANY.test(line)) {
    addSignal(found, "sent-by");
    const sender = SENT_BY.exec(line)?.[1];
    if (sender) setFrom(found, sender);
  }
}

/// Whether `text` reads as another agent's output.
export const readsAsAgent = (text: string) => agentText(text).signals.length > 0;

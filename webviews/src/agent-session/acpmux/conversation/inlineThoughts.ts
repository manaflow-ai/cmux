// Reasoning a model wrote into its reply's text rather than the harness's thought channel: Gemini
// through an OpenAI-compatible endpoint wraps its thought summaries in `<thought>` tags, DeepSeek
// R1, Qwen, MiniMax, GLM and Kimi write `<think>` blocks, and a chat template that opened the block
// in the prompt leaves only the closing `</think>`. The pane drew those words as the reply, so a
// finished turn's answer held the model's thinking beside its closed "Worked for", and a running
// turn's every step drew it in the open. Read out of the text, each block draws as a thought does
// (an activity row with a thought item: folded, under the turn's fold), whatever the harness or the
// model, and the reply keeps only what the model said to the person.
import type { AcpmuxRow } from "../model";
import { RowMemo } from "../../shared/rowMemo";

/// One stretch of an assistant row's text: the model's reasoning, or its words to the person.
export type InlinePart = { thought: boolean; text: string };

/// The tag names models wrap their reasoning in.
const NAMES = "think|thinking|thought|reasoning";
/// An opening tag at the start of a line (up to three spaces before it, as Markdown allows): a tag
/// inside a sentence, inline code (`` `<think>` ``) or an indented code block is the model writing
/// about tags, never one. Text may follow it on its line (Gemini's `<thought>**Heading**`) only where
/// a block can open (``opensHere``).
const OPEN = new RegExp(`^ {0,3}<(${NAMES})>`, "i");
/// The same tag alone on its line, which opens a block anywhere.
const OPEN_ALONE = new RegExp(`^ {0,3}<(${NAMES})>[ \t]*\r?\n?$`, "i");
/// A closing tag with no opening one before it, alone on its line and followed by a blank line or
/// the end (DeepSeek's `</think>\n\n`): the chat template opened the block, so everything before it
/// was reasoning.
const ORPHAN_CLOSE = new RegExp(`^ {0,3}</(${NAMES})>[ \t]*\r?\n?$`, "i");
/// A fenced code block's fence (CommonMark): its marker run and what follows it. Tags inside one are code.
const FENCE = /^ {0,3}(`{3,}|~{3,})(.*)$/;
const BLANK = /^[ \t]*\r?\n?$/;

function hasNonWhitespace(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32 || (c >= 9 && c <= 13)) continue;
    if (c < 128) return true;
    return text.slice(i, end).trim().length > 0;
  }
  return false;
}

/// Pre-compiled closing-tag matchers for the four supported reasoning tag names.
const CLOSE_TAG_PATTERNS = new Map<string, RegExp>([
  ["think", /<(\/?)think>/gi],
  ["thinking", /<(\/?)thinking>/gi],
  ["thought", /<(\/?)thought>/gi],
  ["reasoning", /<(\/?)reasoning>/gi],
]);

const REASONING_TAG_HINT = /<\/?(?:think|thinking|thought|reasoning)>/i;
const LEADING_BLANKS_RE = /^(?:[ \t]*\r?\n)+/;

/// `text` as its reasoning and its reply, in order; undefined when it holds no reasoning block. An
/// opening tag never closed (yet) makes the rest reasoning: the model is still thinking.
function appendPart(parts: InlinePart[], thought: boolean, part: string): void {
  if (!part) return;
  const last = parts.length > 0 ? parts[parts.length - 1] : undefined;
  if (last && last.thought === thought) last.text += part;
  else parts.push({ thought, text: part });
}

export function inlineParts(text: string): InlinePart[] | undefined {
  if (!text.includes("<") || !REASONING_TAG_HINT.test(text)) return undefined;
  let parts: InlinePart[] | undefined;
  // The open fence, by its marker character and length: only a run of the same character at least
  // as long, with nothing after it, closes it.
  let fence: { char: string; length: number } | undefined;
  let at = 0;
  let from = 0;
  let found = false;
  // Incremental O(1) equivalents of `Boolean(text.slice(from, at).trim())` and `Boolean(text.slice(0, at).trim())`,
  // avoiding O(N^2) prefix slicing on inputs with repeated `<think> ...` or `</think>` lines.
  let nonWsSinceFrom = false;
  let nonWsBeforeAt = false;
  while (at < text.length) {
    const end = text.indexOf("\n", at);
    const lineEnd = end < 0 ? text.length : end + 1;
    const contentEnd = end < 0 ? text.length : end > at && text.charCodeAt(end - 1) === 13 ? end - 1 : end;
    // Skip up to 3 leading spaces to cheaply test whether this line can possibly start a fence or tag.
    let lead = at;
    const maxLead = Math.min(contentEnd, at + 3);
    while (lead < maxLead && text.charCodeAt(lead) === 32) lead += 1;
    const firstChar = lead < contentEnd ? text.charCodeAt(lead) : -1;

    if (
      (firstChar === 96 || firstChar === 126) &&
      lead + 2 < contentEnd &&
      text.charCodeAt(lead + 1) === firstChar &&
      text.charCodeAt(lead + 2) === firstChar
    ) {
      const fenced = FENCE.exec(text.slice(at, contentEnd));
      if (fenced) {
        const run = fenced[1]!;
        if (fence === undefined) fence = { char: run[0]!, length: run.length };
        else if (run[0] === fence.char && run.length >= fence.length && !fenced[2]!.trim()) fence = undefined;
        nonWsSinceFrom = true;
        nonWsBeforeAt = true;
        at = lineEnd;
        continue;
      }
    }
    if (fence !== undefined) {
      nonWsSinceFrom = true;
      nonWsBeforeAt = true;
      at = lineEnd;
      continue;
    }
    if (firstChar !== 60) {
      if (!nonWsSinceFrom || !nonWsBeforeAt) {
        if (hasNonWhitespace(text, at, contentEnd)) {
          nonWsSinceFrom = true;
          nonWsBeforeAt = true;
        }
      }
      at = lineEnd;
      continue;
    }
    const line = text.slice(at, lineEnd);
    if (!found && ORPHAN_CLOSE.test(line) && nonWsBeforeAt) {
      const next = text.indexOf("\n", lineEnd);
      const following = text.slice(lineEnd, next < 0 ? text.length : next + 1);
      if (BLANK.test(following)) {
        if (!parts) parts = [];
        appendPart(parts, true, text.slice(from, at));
        found = true;
        at = from = lineEnd;
        nonWsSinceFrom = false;
        nonWsBeforeAt = true;
        continue;
      }
    }
    const open = OPEN.exec(line);
    const opensHere = !nonWsSinceFrom && (found || from === 0);
    if (!open || !(OPEN_ALONE.test(line) || opensHere)) {
      nonWsSinceFrom = true;
      nonWsBeforeAt = true;
      at = lineEnd;
      continue;
    }
    found = true;
    if (!parts) parts = [];
    appendPart(parts, false, text.slice(from, at));
    const bodyStart = at + open[0].length;
    const close = closeOf(text, bodyStart, open[1]!);
    if (!close) {
      appendPart(parts, true, text.slice(bodyStart));
      from = at = text.length;
      break;
    }
    appendPart(parts, true, text.slice(bodyStart, close.at));
    at = from = close.end;
    nonWsSinceFrom = false;
    nonWsBeforeAt = true;
  }
  if (!found || !parts) return undefined;
  appendPart(parts, false, text.slice(from));
  let write = 0;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    // A reply's leading blank lines go, never its indentation (an indented code block's).
    const value = part.thought ? part.text.trim() : part.text.replace(LEADING_BLANKS_RE, "");
    if (value.trim()) {
      part.text = value;
      parts[write] = part;
      write += 1;
    }
  }
  parts.length = write;
  return parts;
}

const EXTRA_CLOSE_TAG_CACHE_LIMIT = 64;
const EXTRA_CLOSE_TAG_PATTERNS = new Map<string, RegExp>();

function closeTagPattern(name: string): RegExp {
  const lower = name.toLowerCase();
  const builtIn = CLOSE_TAG_PATTERNS.get(lower);
  if (builtIn) return builtIn;
  const cached = EXTRA_CLOSE_TAG_PATTERNS.get(lower);
  if (cached) {
    EXTRA_CLOSE_TAG_PATTERNS.delete(lower);
    EXTRA_CLOSE_TAG_PATTERNS.set(lower, cached);
    return cached;
  }
  const pattern = new RegExp(`<(/?)${lower}>`, "gi");
  if (EXTRA_CLOSE_TAG_PATTERNS.size >= EXTRA_CLOSE_TAG_CACHE_LIMIT) {
    const oldest = EXTRA_CLOSE_TAG_PATTERNS.keys().next().value;
    if (oldest !== undefined) EXTRA_CLOSE_TAG_PATTERNS.delete(oldest);
  }
  EXTRA_CLOSE_TAG_PATTERNS.set(lower, pattern);
  return pattern;
}

/// Where the block of `name` opened before `from` closes, counting the same tag opened inside it.
function closeOf(text: string, from: number, name: string): { at: number; end: number } | undefined {
  const tags = closeTagPattern(name);
  tags.lastIndex = from;
  let depth = 1;
  for (let tag = tags.exec(text); tag; tag = tags.exec(text)) {
    depth += tag[1] ? -1 : 1;
    if (depth === 0) return { at: tag.index, end: tag.index + tag[0].length };
  }
  return undefined;
}

const split = new RowMemo<AcpmuxRow, readonly AcpmuxRow[] | null>();

/// An assistant row with reasoning in its text (``inlineParts``) as the rows it draws: each block of
/// reasoning an activity row holding one thought, each stretch of reply an assistant row, in order.
/// The last reply keeps the row's own id, so the answer, its actions and its fold keys stay the
/// row's; the pieces before it take ids under it. Undefined for any other row. One answer per row
/// object.
export function inlineThoughtRows(row: AcpmuxRow): readonly AcpmuxRow[] | undefined {
  if (row.kind !== "assistant" || !row.text) return undefined;
  const known = split.get(row);
  if (known !== undefined) return known ?? undefined;
  const parts = inlineParts(row.text);
  const rows = parts ? piecesOf(row, parts) : null;
  split.set(row, rows);
  return rows ?? undefined;
}

function piecesOf(row: AcpmuxRow, parts: readonly InlinePart[]): AcpmuxRow[] {
  // ES2022 has no findLastIndex (tsconfig `lib`).
  let lastSaid = parts.length - 1;
  while (lastSaid >= 0 && parts[lastSaid]!.thought) lastSaid--;
  const { assistantPhase: _phase, textComplete: _complete, text: _text, ...rest } = row;
  const out: AcpmuxRow[] = [];
  for (let index = 0; index < parts.length; index += 1) {
    const part = parts[index]!;
    const streaming = row.streaming === true && index === parts.length - 1;
    if (!part.thought) {
      const next: AcpmuxRow = {
        ...row,
        id: index === lastSaid ? row.id : `${row.id}:said-${index}`,
        text: part.text,
      };
      // Only the last of a final answer's words is the answer; the words before its reasoning are not.
      if (index !== lastSaid)
        next.assistantPhase = row.assistantPhase === "final_answer" ? "commentary" : row.assistantPhase;
      if (row.streaming !== undefined) next.streaming = streaming;
      out.push(next);
      continue;
    }
    const thoughtRow: AcpmuxRow = {
      ...rest,
      id: `${row.id}:thought-${index}`,
      kind: "activity",
      toolCount: 0,
      items: [{ kind: "thought", text: part.text }],
    };
    if (row.streaming !== undefined) thoughtRow.streaming = streaming;
    out.push(thoughtRow);
  }
  return out;
}

// PLANTED compile break (fast-gates proof, cmux-break-plant). Do not merge.
export const plantedWebviewsBreak: number = "not a number";

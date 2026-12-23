// A long prompt collapses as Claude's does (Leo 2026-10-21): its first twenty lines, the last one
// fading out, with Show more / Show less under them (UserBubble.tsx). It is one fold for the whole
// message: a block the composer sent as a paste is part of the message's one text body
// (`oneBody`), never a card or a fold of its own inside the bubble (ask-14d16a6247; Leo,
// 2026-11-07: "Like just don't separate these out. And, like, I thought we said, you know, remove
// these inner bubbles, inner, inner cards."). model.ts estimates the row from the same numbers, so
// a prompt that mounts moves nothing below it.

import { sliceWhole } from "../../../ui/wholeChars";
import { agentText } from "../agentText";
import type { Translate } from "../i18n";
import type { PromptContentPart } from "../model";
import { sentPromptFindText, sentUIPick } from "./sentUIPickModel";

/// A prompt taller than this many lines opens collapsed to them: twenty, twice the ten it was (Leo,
/// 2026-11-07: "I feel like we should show more than we are showing right now"). conversation.css
/// `.cv-user__text.is-clamped` clamps at the same count.
export const COLLAPSED_PROMPT_LINES = 20;
/// The Show more line under a collapsed prompt (`.cv-user__more`: 4px above a 20px line).
export const PROMPT_MORE_HEIGHT = 24;
/// The "Pasted from <agent>" line over a paste another agent wrote, which stays apart from the
/// person's words (PromptText.tsx PastedText): a 20px line 4px over the paste (`.cv-user__pasted-from`).
export const PASTE_FROM_HEIGHT = 24;
/// Before the bubble is laid out (and where it never is), a prompt longer than this many
/// characters is taken to wrap past the collapsed lines.
const LONG_PROMPT_CHARS = 2_000;

/// The collapsed height of prompt content `height` tall in `lineHeight` lines: itself when it fits
/// the collapsed lines, else those lines and the Show more line.
export function collapsedPromptHeight(height: number, lineHeight: number): number {
  const limit = COLLAPSED_PROMPT_LINES * lineHeight;
  return height > limit + 1 ? limit + PROMPT_MORE_HEIGHT : height;
}

/// A prompt longer than this many characters (a pasted log, a base64 blob) draws as literal text in
/// one text node: no Markdown, no link scan and no break points, each of which costs the main thread
/// per character or per token, and a prompt of megabytes froze the chat that held it (Leo,
/// 2026-10-31: "this is completely hardlocked bc of message size"). Collapsed, it draws only its
/// head (`HUGE_PROMPT_HEAD_CHARS`), far more than twenty lines at any width; Show more draws it whole.
export const HUGE_PROMPT_CHARS = 200_000;
export const HUGE_PROMPT_HEAD_CHARS = 4_000;

export const isHugePrompt = (text: string) => text.length > HUGE_PROMPT_CHARS;

/// Whether a prompt's text makes it huge: one of its text parts is. Run it on the parts `oneBody`
/// joined, so a paste counts as the message's text it is.
export const hasHugeTypedPart = (parts: readonly { kind: string; text?: string }[]) =>
  parts.some((part) => part.kind === "text" && typeof part.text === "string" && isHugePrompt(part.text));

/// A huge prompt's typed parts as its collapsed bubble draws them: the parts within its first `chars`
/// characters of typed text, the last one cut short, and nothing after. A paste or an attachment is
/// a chip whatever its length, so it counts nothing. `huge` marks a part cut from a huge one, which
/// draws literally as its whole text does once open; a short part beside a big paste keeps its
/// Markdown.
export function headParts<T extends { kind: string }>(
  parts: readonly T[],
  chars: number,
  typed: (part: T) => string | undefined,
): (T & { huge?: boolean })[] {
  const out: (T & { huge?: boolean })[] = [];
  let left = chars;
  for (const part of parts) {
    if (left <= 0) break;
    const text = typed(part);
    if (text === undefined) {
      out.push(part);
      continue;
    }
    const head = promptHead(text, left);
    out.push(head === text ? part : { ...part, text: head, huge: isHugePrompt(text) });
    left -= head.length;
  }
  return out;
}

/// The first `chars` UTF-16 units of `text`, never ending inside a surrogate pair.
export function promptHead(text: string, chars: number): string {
  if (text.length <= chars) return text;
  const code = text.charCodeAt(chars - 1);
  return text.slice(0, code >= 0xd800 && code <= 0xdbff ? chars - 1 : chars);
}

/// Whether a prompt is likely taller than the collapsed lines, before it is laid out.
const WS_RUN_RE = /\s+/g;
const TRAIL_WS_RE = /\s$/;
const LEAD_WS_RE = /^\s/;
const TRIM_BLANK_LINES_RE = /^(?:[ \t]*(?:\r\n|[\n\r\u2028\u2029]))+|(?:(?:\r\n|[\n\r\u2028\u2029])[ \t]*)+$/g;

export function looksLongPrompt(text: string): boolean {
  if (text.length > LONG_PROMPT_CHARS) return true;
  let breaks = 0;
  let at = text.indexOf("\n");
  while (at >= 0) {
    breaks += 1;
    if (breaks >= COLLAPSED_PROMPT_LINES) return true;
    at = text.indexOf("\n", at + 1);
  }
  return false;
}

/// A pasted block of a prompt's text: UTF-16 offsets, `start` inclusive, `end` exclusive.
export type PasteRange = { start: number; end: number };

/// The pasted blocks a `user_message` names (`pasted: [{start, end}]`), as acpmux records the
/// prompt's text blocks the composer marked `_meta.cmux.pasted`: sorted, inside `text`, non-empty
/// and not overlapping. Anything else is left out, so a malformed record draws plain text.
export function pasteRanges(value: unknown, text: string): PasteRange[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const textLen = text.length;
  const ranges: PasteRange[] = [];
  for (let i = 0; i < value.length; i += 1) {
    const raw = value[i];
    if (typeof raw !== "object" || raw === null) continue;
    const { start, end } = raw as PasteRange;
    if (Number.isInteger(start) && Number.isInteger(end) && start >= 0 && end <= textLen && start < end) {
      ranges.push({ start, end });
    }
  }
  if (ranges.length === 0) return [];
  if (ranges.length > 1) ranges.sort((a, b) => a.start - b.start);
  const kept: PasteRange[] = [ranges[0]!];
  let lastEnd = ranges[0]!.end;
  for (let i = 1; i < ranges.length; i += 1) {
    const range = ranges[i]!;
    if (range.start >= lastEnd) {
      kept.push(range);
      lastEnd = range.end;
    }
  }
  return kept;
}

/// A prompt's text cut at its pasted blocks: the typed parts, without the line break that joined
/// each to a paste (acpmux joins a prompt's text blocks with one), and the pastes.
export type PromptPart = { kind: "text"; text: string } | { kind: "paste"; text: string; index: number };

export function promptParts(text: string, ranges: readonly PasteRange[]): PromptPart[] {
  const parts: PromptPart[] = [];
  const len = text.length;
  let at = 0;
  const pushTyped = (from: number, to: number) => {
    let start = from;
    let end = to;
    if (from > 0 && start < end && text.charCodeAt(start) === 10) start += 1;
    if (to < len && start < end && text.charCodeAt(end - 1) === 10) end -= 1;
    if (end > start) parts.push({ kind: "text", text: start === 0 && end === len ? text : text.slice(start, end) });
  };
  for (let index = 0; index < ranges.length; index += 1) {
    const range = ranges[index]!;
    pushTyped(at, range.start);
    parts.push({ kind: "paste", text: text.slice(range.start, range.end), index });
    at = range.end;
  }
  pushTyped(at, len);
  return parts;
}

/// A line break as pasted text can carry it: \n, \r\n, a lone \r (classic Mac text), or Unicode's
/// line and paragraph separators (U+2028, U+2029), which rich-text editors put for a soft return.
/// The prompt field's own paste turns \r into \n; a VS Code paste, a drop and a file keep theirs.
export const PASTE_LINE_BREAK = /\r\n|[\n\r\u2028\u2029]/g;

/// A paste chip's name: the paste's first words, on one line.
const PASTE_BREAK_EXEC = /\r\n|[\n\r\u2028\u2029]/g;

export function pasteName(text: string): string {
  const len = text.length;
  let line = "";
  let start = 0;
  PASTE_BREAK_EXEC.lastIndex = 0;
  for (;;) {
    const match = PASTE_BREAK_EXEC.exec(text);
    const end = match ? match.index : len;
    if (end > start) {
      const candidate = text.slice(start, end).trim();
      if (candidate) {
        line = candidate;
        break;
      }
    }
    if (!match) break;
    start = end + match[0].length;
  }
  if (!line) return "";
  const words = line.replace(WS_RUN_RE, " ");
  return words.length > 40 ? `${sliceWhole(words, 39).trimEnd()}…` : words;
}

/// A paste's line count (a final line break ends its last line, not a new one). Counts every break
/// PASTE_LINE_BREAK names, so text whose lines end in \r or U+2028 is not "1 line".
export function pasteLines(text: string): number {
  let end = text.length;
  if (end > 0) {
    const last = text.charCodeAt(end - 1);
    if (last === 10) {
      end -= end >= 2 && text.charCodeAt(end - 2) === 13 ? 2 : 1;
    } else if (last === 13 || last === 0x2028 || last === 0x2029) {
      end -= 1;
    }
  }
  if (end === 0) return 1;
  // Fast native SIMD indexOf path when the paste uses only LF or CRLF (no lone CR or Unicode separators).
  if (!text.includes("\u2028") && !text.includes("\u2029")) {
    const hasCr = text.includes("\r");
    if (!hasCr) {
      let count = 1;
      let at = text.indexOf("\n");
      while (at >= 0 && at < end) {
        count += 1;
        at = text.indexOf("\n", at + 1);
      }
      return count;
    }
  }
  const body = end === text.length ? text : text.slice(0, end);
  let count = 1;
  PASTE_BREAK_EXEC.lastIndex = 0;
  while (PASTE_BREAK_EXEC.exec(body) !== null) count += 1;
  return count;
}

/// How the runs of one sent message's text join where a paste meets typed text or another paste
/// (sentPasteJoin.experiment.ts): as the draft had them, with a blank line, or with a line break.
export type PasteJoin = "typed" | "paragraph" | "line";

/// One run of a body: its text, and whether the person typed it (else it was pasted).
export type BodyRun = { text: string; typed: boolean };

/// One body's text from its runs, in order. `typed` keeps what was between them in the draft:
/// `between` is "" for runs the composer placed, where the space or line breaks typed around a
/// paste are typed runs of their own, so a typed run meets a paste with nothing between; two pastes
/// side by side, or a run and a paste that meet with no space at all (a big paste's chip put right
/// after a word), get acpmux's line break. `between` is "\n" for a record that kept only acpmux's
/// join of its text blocks (hub/session.rs `prompt_text`), so a recorded prompt reads as recorded.
/// `paragraph` and `line` drop the blank lines at each run's ends and runs of only space, and put a
/// blank line or one line break between the rest.
export function joinRuns(runs: readonly BodyRun[], join: PasteJoin, between: string): string {
  const len = runs.length;
  if (len === 0) return "";
  if (join === "typed") {
    let text = runs[0]!.text;
    for (let i = 1; i < len; i += 1) {
      const last = runs[i - 1]!;
      const run = runs[i]!;
      if (between) {
        text += between + run.text;
      } else {
        const asDrafted = (last.typed || run.typed) && (TRAIL_WS_RE.test(last.text) || LEAD_WS_RE.test(run.text));
        text += (asDrafted ? "" : "\n") + run.text;
      }
    }
    return text;
  }
  const sep = join === "paragraph" ? "\n\n" : "\n";
  let out = "";
  let hasOut = false;
  for (let i = 0; i < len; i += 1) {
    const cleaned = runs[i]!.text.replace(TRIM_BLANK_LINES_RE, "");
    if (cleaned.trim() === "") continue;
    out = hasOut ? out + sep + cleaned : cleaned;
    hasOut = true;
  }
  return out;
}

/// A sent message's parts with each run of typed text and the person's pastes made one text part:
/// the message is one continuous body, and only what `joins` leaves out (an attachment, a paste
/// another agent wrote) stands apart from it. `joins` gives a part's text when it is part of the
/// body, else undefined.
export function oneBody<T extends { kind: string }>(
  parts: readonly T[],
  joins: (part: T) => string | undefined,
  join: PasteJoin,
  between: string,
): (T | { kind: "text"; text: string })[] {
  const out: (T | { kind: "text"; text: string })[] = [];
  let run: BodyRun[] = [];
  const flush = () => {
    const text = run.length ? joinRuns(run, join, between) : "";
    if (text) out.push({ kind: "text", text });
    run = [];
  };
  for (const part of parts) {
    const text = joins(part);
    if (text === undefined) {
      flush();
      out.push(part);
    } else run.push({ text, typed: part.kind === "text" });
  }
  flush();
  return out;
}

/// Whether a paste stands apart from the message's body: one that reads as another agent's output
/// (agentText.ts), which keeps its "Pasted from" line (ask-fa4c523fa8). Every other paste is the
/// person's words, part of the body.
export const agentPaste = (text: string) => agentText(text).signals.length > 0;

/// "Pasted from Codex", over a paste another agent wrote; undefined for a person's.
export function pastedFrom(t: Translate, text: string): string | undefined {
  const { signals, from } = agentText(text);
  if (!signals.length) return undefined;
  return from ? t("transcript.pastedFrom", { name: from }) : t("transcript.pastedFromAgent");
}

/// A recorded prompt (its text and `user_message.pasted` ranges) as its bubble draws it: one body
/// of its typed text and the person's pastes, a paste another agent wrote apart. The record kept
/// only acpmux's join of its text blocks, so as typed it reads as recorded.
export const recordedBody = (text: string, pasted: readonly PasteRange[], join: PasteJoin) =>
  oneBody(
    promptParts(text, pasted),
    (part) => (part.kind === "paste" && agentPaste(part.text) ? undefined : part.text),
    join,
    "\n",
  );

/// The text of a body `drawnBody` gave, as the bubble draws it: each text part (the runs as
/// `joinRuns` joined them) and each paste apart from it, a line break between two of them, where
/// the bubble starts a new line (InlinePromptContent.tsx; a paste apart is a block of its own). An
/// attachment draws only as its chip, so a text file's body is not in it.
export function bodyText(body: readonly { kind: string; text?: string }[]): string {
  let out = "";
  let has = false;
  for (let i = 0; i < body.length; i += 1) {
    const part = body[i]!;
    if ((part.kind === "text" || part.kind === "pasted") && part.text !== undefined) {
      out = has ? `${out}\n${part.text}` : part.text;
      has = true;
    }
  }
  return out;
}

/// What Find reads of a body `drawnBody` gave: its `bodyText`, and each text file's body where its
/// chip draws it, opened (InlinePromptContent.tsx PromptTextFile, which Find opens to a match, as
/// it opened the paste card that drew it before); for an inspector pick's file, the report its chip
/// opens to, never the name and fence it went with (SentUIPick.tsx). The fold measures `bodyText`
/// alone: closed, a file's body takes no room.
export function findBodyText(body: readonly PromptContentPart[]): string {
  let out = "";
  let has = false;
  for (let i = 0; i < body.length; i += 1) {
    const part = body[i]!;
    let piece: string | undefined;
    if (part.kind === "text") piece = sentPromptFindText(part.text);
    else if (part.kind === "pasted") piece = part.text;
    else if (part.kind === "file") {
      const stored = blockText(part);
      if (stored !== undefined) piece = sentUIPick(stored)?.text ?? stored;
    }
    if (piece !== undefined) {
      out = has ? `${out}\n${piece}` : piece;
      has = true;
    }
  }
  return out;
}

/// A placed prompt's text as Find reads it (`findBodyText` of its `drawnBody`), so typed words and
/// a paste joined as the draft had them search as they read, and a text file's body is found behind
/// its chip. A match never points at undrawn words, nor misses one across a paste's edge.
export const drawnPromptText = (parts: readonly PromptContentPart[], join: PasteJoin) =>
  findBodyText(drawnBody(parts, join));

/** The text block a part went to the agent as (typed text, a pasted block, a text file's body), or
 * none for an attachment. */
export function blockText(part: PromptContentPart): string | undefined {
  if (part.kind === "text") return part.text;
  if (part.kind === "pasted" || (part.kind === "file" && !part.uri)) return part.text;
  return undefined;
}

/** The parts the strip setting moves to the band above the bubble: attachments, not what reads as
 * the prompt's text (typed text, pasted blocks and a text file's body stay in the bubble, as a
 * legacy prompt's do), so the bubble keeps the recorded text whole. */
export function isStripMedia(part: PromptContentPart): part is Exclude<PromptContentPart, { kind: "text" }> {
  return blockText(part) === undefined;
}

/** A part's text when it is part of the message's one body: typed text, or a paste of the
 * person's (not one another agent wrote, which stands apart with its "Pasted from" line). */
function bodyPartText(part: PromptContentPart): string | undefined {
  if (part.kind === "text") return part.text;
  if (part.kind === "pasted" && part.text !== undefined && !agentPaste(part.text)) return part.text;
  return undefined;
}

/// A placed prompt's parts as its bubble draws them (InlinePromptContent.tsx): one text body of its
/// typed words and the person's pastes between two attachments, as the draft read; a paste another
/// agent wrote apart; each attachment (a text file too) its chip, its body undrawn. What the bubble
/// draws and the row's height estimate measures (model.ts), so the two never disagree.
export const drawnBody = (parts: readonly PromptContentPart[], join: PasteJoin) =>
  oneBody(parts, bodyPartText, join, "");

/// The typed part a placed prompt starts with, by its place in its `drawnBody`, past attachments placed before it (as send
/// reads the prompt's first word): its first word draws as a command when it names one. -1 when a paste starts it.
export function firstTypedPart(body: readonly { kind: string; text?: string }[]): number {
  const first = body.findIndex((part) => part.kind === "pasted" || (part.kind === "text" && part.text?.trim() !== ""));
  return body[first]?.kind === "text" ? first : -1;
}

/// The parts a recorded prompt draws in its bubble in their order (UserBubble.tsx `hasInterleaved`),
/// or undefined when it keeps the legacy bands above a bubble of its recorded text. Placed: the pane
/// marked an attachment so, or text follows an attachment, which the old shape never has. A placed
/// prompt's attachment the composer left in the strip (unmarked) draws in the band, not the bubble.
export function inlineBubbleParts(parts: readonly PromptContentPart[]): PromptContentPart[] | undefined {
  let firstMedia = -1;
  let placed = false;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.kind !== "text") {
      if (firstMedia < 0) firstMedia = i;
      if (part.placed === true) placed = true;
    }
  }
  if (firstMedia < 0) return undefined;
  if (placed) {
    let interleaved = false;
    for (let i = 0; i < parts.length; i += 1) {
      if (!isStripMedia(parts[i]!)) {
        interleaved = true;
        break;
      }
    }
    if (!interleaved) return undefined;
    const out: PromptContentPart[] = [];
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i]!;
      if (!isStripMedia(part) || part.placed === true) out.push(part);
    }
    return out;
  }
  for (let i = firstMedia + 1; i < parts.length; i += 1) {
    if (parts[i]!.kind === "text") return parts.slice();
  }
  return undefined;
}

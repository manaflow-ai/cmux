// The composer knows what was pasted, so a paste goes as pasted, never as the person's own words
// (ask-fa4c523fa8; Leo, 2026-11-06: "it should be automatically attributable, so it doesn't just
// pass off as one of my messages"). A huge paste is already a chip (pastedChips.ts); a paste that
// stays in the draft as text is remembered here as its place in the draft, kept through the edits
// around it, and when the prompt goes, each one still there as pasted becomes a placed paste chip in
// its place: its own block marked `_meta.cmux.pasted`
// (attachments.ts `promptBlocks`), which acpmux records as a pasted range and the agent reads
// between "pasted by the person" marks (hub/prompt_attribution.rs). The text sent is the same.
//
// A paste is the one the person pasted, never the same words typed elsewhere: its place, not its
// text, says which. A short one-line paste (a path, a word, a name) stays the person's text: it is
// not a block of someone else's words. A paste the person edited inside is theirs too; acpmux still
// notes one that reads as another agent's (`agentText`). Words typed right before or after it are
// the person's, and it stays pasted.
import { type ComposerAttachment, INLINE_ATTACHMENT_MARK, inlineToken } from "../attachments";
import { pastedTextAttachment } from "../pastedText";
import { readsAsAgent } from "../agentText";

/// A paste of at least this many characters, or more than one line, goes as a block of its own.
export const MARKED_PASTE_CHARS = 200;
/// The pastes a draft remembers, newest kept: a draft rarely holds more, and the send's scan stays
/// bounded however much was pasted and deleted.
export const REMEMBERED_PASTES = 16;

/// Whether a paste of `text` that stays in the draft goes as a pasted block.
export function marksPaste(text: string): boolean {
  const body = text.trim();
  if (!body) return false;
  return body.length >= MARKED_PASTE_CHARS || /\S[^\S\n]*\n[\s\S]*\S/.test(body) || readsAsAgent(body);
}

/// One paste still in the draft: where it is in the draft's text (the field's `agentText`), and the
/// text it had there.
export type PasteRange = { start: number; end: number; text: string };

/// What the draft's pastes are: the draft's text as last seen, each paste's place in it, and pastes
/// taken as text whose place the next edit shows.
export type PasteMemory = { value: string; ranges: readonly PasteRange[]; pending: readonly string[] };

export const NO_PASTES: PasteMemory = { value: "", ranges: [], pending: [] };

/// `memory` with `text` just pasted as text: its place is found at the edit it makes (`edited`).
export function pasted(memory: PasteMemory, text: string): PasteMemory {
  if (!marksPaste(text)) return memory;
  return { ...memory, pending: [...memory.pending, text].slice(-REMEMBERED_PASTES) };
}

/// `memory` after the draft's text became `next`. The edit is the part between the text both share
/// at the start and at the end: a paste before it moves with it, one after it stays, and one it
/// changed inside is the person's now. When the same text sits on both sides of the edit, the text
/// alone cannot say where it was made: `caret` (the caret's offset in `next` after it) does, and
/// with none a paste stays whole wherever one reading of the edit keeps it so (the field reports
/// its caret only within the first paragraph, so the composer passes none). A paste just
/// taken is found in what the edit put in, and its place is the paste as the field put it there:
/// its space or line breaks at either end kept only where the field kept them too.
export function edited(memory: PasteMemory, next: string, caret?: number): PasteMemory {
  const prev = memory.value;
  if (prev === next && !memory.pending.length) return memory;
  const most = Math.min(prev.length, next.length);
  // The edit read from the start (as late as it can be) and from the end (as early as it can be).
  let late = 0;
  while (late < most && prev[late] === next[late]) late += 1;
  let tail = 0;
  while (tail < most - late && prev[prev.length - 1 - tail] === next[next.length - 1 - tail]) tail += 1;
  let suffix = 0;
  while (suffix < most && prev[prev.length - 1 - suffix] === next[next.length - 1 - suffix]) suffix += 1;
  let early = 0;
  while (early < most - suffix && prev[early] === next[early]) early += 1;
  const removed = prev.length - late - tail;
  const put = next.length - late - tail;
  const shift = put - removed;
  // The caret settles it: the edit ends where the caret is.
  const at = caret !== undefined && caret - put >= early && caret - put <= late ? caret - put : undefined;
  const ranges: PasteRange[] = [];
  for (const range of memory.ranges) {
    const first = at ?? early;
    const last = at ?? late;
    // Typing right at a paste's start goes before it; right at its end, after it.
    if (last >= range.end) ranges.push(range);
    else if (first + removed <= range.start)
      ranges.push({ ...range, start: range.start + shift, end: range.end + shift });
  }
  let pending = memory.pending;
  const head = at ?? late;
  const inserted = next.slice(head, head + put);
  const index = inserted ? pending.findIndex((paste) => paste.trim() && inserted.includes(paste.trim())) : -1;
  if (index >= 0) {
    const paste = pending[index]!;
    const core = paste.trim();
    let start = head + inserted.indexOf(core);
    let end = start + core.length;
    const lead = paste.slice(0, paste.length - paste.trimStart().length);
    const trail = paste.slice(paste.trimEnd().length);
    if (lead && start - lead.length >= head && next.slice(start - lead.length, start) === lead) start -= lead.length;
    if (trail && end + trail.length <= head + put && next.slice(end, end + trail.length) === trail) end += trail.length;
    ranges.push({ start, end, text: next.slice(start, end) });
    pending = pending.filter((_, other) => other !== index);
  }
  ranges.sort((one, two) => one.start - two.start);
  return { value: next, ranges: ranges.slice(-REMEMBERED_PASTES), pending };
}

/// Where `text` occurs in `within` for the `nth` time (overlaps counted), or -1.
function occurrence(within: string, text: string, nth: number): number {
  let at = within.indexOf(text);
  for (let seen = 0; at >= 0 && seen < nth; seen += 1) at = within.indexOf(text, at + 1);
  return at;
}

/// How many times `text` occurs in `within` before `start` (overlaps counted).
function occurrencesBefore(within: string, text: string, start: number): number {
  let count = 0;
  for (let at = within.indexOf(text); at >= 0 && at < start; at = within.indexOf(text, at + 1)) count += 1;
  return count;
}

/// The prompt with each paste still in the draft (`memory`) put in its place as a placed paste
/// chip. The prompt's text is the draft's with its attachments placed and its ends trimmed, so a
/// paste is found there as the same occurrence of its text it is in the draft: a copy typed before
/// or after it stays typed. A paste the trim cut at the prompt's start or end is found without the
/// space it lost there. Text that holds an attachment's mark is left as it is (no plain paste).
export function markPastes(
  prompt: { text: string; attachments: ComposerAttachment[] },
  memory: Pick<PasteMemory, "value" | "ranges">,
): { text: string; attachments: ComposerAttachment[] } {
  const spans: { start: number; end: number }[] = [];
  for (const range of memory.ranges) {
    if (memory.value.slice(range.start, range.end) !== range.text) continue;
    if (range.text.includes(INLINE_ATTACHMENT_MARK) || !range.text.trim()) continue;
    // As it was, then without the space the prompt's trim cut at its end, at its start, or both.
    const end = range.text.trimEnd();
    const both = range.text.trim();
    const forms = [
      [range.text, 0],
      [end, 0],
      [range.text.trimStart(), range.text.length - range.text.trimStart().length],
      [both, range.text.indexOf(both)],
    ] as const;
    for (const [text, offset] of forms) {
      const nth = occurrencesBefore(memory.value, text, range.start + offset);
      const at = occurrence(prompt.text, text, nth);
      if (at < 0) continue;
      const span = { start: at, end: at + text.length };
      if (!spans.some((other) => other.start < span.end && span.start < other.end)) spans.push(span);
      break;
    }
  }
  if (!spans.length) return prompt;
  spans.sort((a, b) => a.start - b.start);
  const added: ComposerAttachment[] = [];
  let text = "";
  let from = 0;
  for (const span of spans) {
    const chip: ComposerAttachment = { ...pastedTextAttachment(prompt.text.slice(span.start, span.end)), inline: true };
    added.push(chip);
    text += prompt.text.slice(from, span.start) + inlineToken(chip.id);
    from = span.end;
  }
  text += prompt.text.slice(from);
  return { text, attachments: [...prompt.attachments, ...added] };
}

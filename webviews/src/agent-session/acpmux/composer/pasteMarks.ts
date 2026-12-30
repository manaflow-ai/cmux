// The composer knows what was pasted, so a paste goes as pasted, never as the person's own words
// (ask-fa4c523fa8; Leo, 2026-11-06: "it should be automatically attributable, so it doesn't just
// pass off as one of my messages"). A huge paste is already a chip (pastedChips.ts); a paste that
// stays in the draft as text is remembered here, and when the prompt goes, each one still in its
// text as pasted becomes a placed paste chip in its place: its own block marked `_meta.cmux.pasted`
// (attachments.ts `promptBlocks`), which acpmux records as a pasted range and the agent reads
// between "pasted by the person" marks (hub/prompt_attribution.rs). The text sent is the same.
//
// Only a paste that reads as another agent's output (agentText.ts: a "From" header, a Trace-ID
// line, a generated-with footer, a review receipt), or an oversized one put back in the prompt as
// text (pastedText.ts `isLargePaste`), is marked: the rest of what the person pastes
// (their notes, a dictation app's text, a quote) stays their prompt's text, as it was before marks
// (ask-42dfdea96c; Leo, 2026-11-07: "You don't want to show it as pasted text when it wasn't pasted
// text in the first place. This is a misattribution."). The bubble draws a marked paste as the prompt's
// own text too (PromptText.tsx, its one body): the mark is for the agent. A paste the person edited is
// theirs; acpmux still notes typed text that reads as another agent's (`agentText`).
import { type ComposerAttachment, escapeTextMarks, INLINE_ATTACHMENT_MARK, inlineToken } from "../attachments";
import { isLargePaste, pastedTextAttachment } from "../pastedText";
import { readsAsAgent } from "../agentText";

/// The pastes a draft remembers, newest kept: a draft rarely holds more, and the send's scan stays
/// bounded however much was pasted and deleted.
export const REMEMBERED_PASTES = 16;

/// Whether a paste of `text` that stays in the draft goes as a pasted block: another agent's output,
/// or a paste past the chip's size. Never an ordinary paste, however many lines it has.
export function marksPaste(text: string): boolean {
  const body = text.trim();
  // The size as the chip measured it (pastedChips.ts `take`): untrimmed, so a paste that was a chip
  // stays marked when Edit in Prompt puts it back as text.
  return body !== "" && (isLargePaste(text) || readsAsAgent(body));
}

/// `pastes` remembered with `text` added, oldest dropped past REMEMBERED_PASTES. The same text
/// pasted twice is remembered twice: each copy in the draft goes as pasted.
export function remember(pastes: readonly string[], text: string): string[] {
  if (!marksPaste(text)) return pastes.slice();
  const start = pastes.length >= REMEMBERED_PASTES ? pastes.length - REMEMBERED_PASTES + 1 : 0;
  const out = pastes.slice(start);
  out.push(text);
  return out;
}

/// The prompt with each remembered paste still in `text` as pasted put in its place as a placed
/// paste chip: as many copies as were pasted, the longest pastes first so a paste inside another
/// is not cut out of it. A paste is found by its text without the space or line breaks around it
/// (the prompt goes trimmed, and the field may drop a trailing line break), so words typed before
/// or after it stay the person's. Text that holds an attachment's mark is left as it is (it is no
/// plain paste any more), and so is any part of the text already placed.
export function markPastes(
  prompt: { text: string; attachments: ComposerAttachment[] },
  pastes: readonly string[],
): { text: string; attachments: ComposerAttachment[] } {
  if (pastes.length === 0 || !prompt.text) return prompt;
  const counts = new Map<string, number>();
  for (let i = 0; i < pastes.length; i += 1) {
    const needle = pastes[i]!.trim();
    if (needle && !needle.includes(INLINE_ATTACHMENT_MARK)) counts.set(needle, (counts.get(needle) ?? 0) + 1);
  }
  if (counts.size === 0) return prompt;
  const ordered = Array.from(counts);
  if (ordered.length > 1) ordered.sort((a, b) => b[0].length - a[0].length);
  // The text as runs: plain text still to search, and the tokens of chips placed so far.
  let runs: { text: string; placed: boolean }[] = [{ text: prompt.text, placed: false }];
  const added: ComposerAttachment[] = [];
  for (let n = 0; n < ordered.length; n += 1) {
    const [needle, count] = ordered[n]!;
    let left = count;
    const nextRuns: { text: string; placed: boolean }[] = [];
    for (let r = 0; r < runs.length; r += 1) {
      const run = runs[r]!;
      if (run.placed || left === 0) {
        nextRuns.push(run);
        continue;
      }
      const runText = run.text;
      let at = runText.indexOf(needle);
      if (at < 0) {
        nextRuns.push(run);
        continue;
      }
      let pos = 0;
      while (at >= 0 && left > 0) {
        const chip: ComposerAttachment = pastedTextAttachment(needle);
        chip.inline = true;
        added.push(chip);
        if (at > pos) nextRuns.push({ text: runText.slice(pos, at), placed: false });
        nextRuns.push({ text: inlineToken(chip.id), placed: true });
        pos = at + needle.length;
        left -= 1;
        at = left > 0 ? runText.indexOf(needle, pos) : -1;
      }
      if (pos < runText.length) nextRuns.push({ text: runText.slice(pos), placed: false });
    }
    runs = nextRuns;
  }
  if (!added.length) return prompt;
  let text = "";
  for (let i = 0; i < runs.length; i += 1) text += runs[i]!.text;
  return { text, attachments: prompt.attachments.length === 0 ? added : prompt.attachments.concat(added) };
}

/// A prompt coming back to the composer (refused, taken back, a steer withdrawn, edited from the
/// queue) with each placed paste chip `markPastes` made at its send put back in its place as text,
/// and that text in `pastes` to remember (`remember`), so the next send marks it as pasted again if
/// it still reads as another agent's. Only a paste past the chip's limit (pastedText.ts
/// `isLargePaste`) comes back as a chip, as it went in: a dictation-length paste was text in the
/// draft (one an older composer marked included), and coming back it stays text, never a "Pasted
/// text · 1.2K characters" chip (ask-14d16a6247). The text goes back as the draft writes the
/// person's text (`escapeTextMarks`), so a U+FFFC run in it never reads as an attachment's place.
export function unmarkPastes(prompt: { text: string; attachments: ComposerAttachment[] }): {
  text: string;
  attachments: ComposerAttachment[];
  pastes: string[];
} {
  const pastes: string[] = [];
  const source = prompt.attachments;
  let text = prompt.text;
  let kept: ComposerAttachment[] | undefined;
  for (let i = 0; i < source.length; i += 1) {
    const chip = source[i]!;
    if (chip.kind === "pasted" && chip.text !== undefined && !isLargePaste(chip.text)) {
      const token = inlineToken(chip.id);
      const at = text.indexOf(token);
      if (at >= 0) {
        if (!kept) kept = source.slice(0, i);
        text = text.slice(0, at) + escapeTextMarks(chip.text) + text.slice(at + token.length);
        pastes.push(chip.text);
        continue;
      }
    }
    if (kept) kept.push(chip);
  }
  return kept ? { text, attachments: kept, pastes } : { ...prompt, pastes };
}

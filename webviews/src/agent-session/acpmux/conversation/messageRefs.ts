// A pull request an agent's message names twice in a row, written two ways ("MERGED #23825
// (4c656ea8) manaflow-ai/cmux#23825 — …"), draws as one chip (IncomingMessageCard.tsx): the second
// spelling goes when only spaces, punctuation and commit SHAs stand between the two. A later
// mention in another sentence ("… and #23825 needs a rebase") is the agent's words and stays.
import { githubReferences } from "../../../githubReferences";

/// What may stand between two spellings of one reference: spaces, brackets, separators and SHAs.
/// A SHA is a whole run of hex digits, so a long run is read one way only (never split in two).
const BETWEEN = /^[\s,;:()[\]/|=·•—–-]*(?:[0-9a-f]{7,40}(?![0-9a-f])[\s,;:()[\]/|=·•—–-]*)*$/;
/// What may follow a repeat that opens a bracket, up to its close: separators, SHAs and other
/// references ("#1 (o/r#1, abc1234, #1)"); words after it ("#5 (#5 broke main)") make it the
/// agent's own.
const BRACKET_REST = /^(?:[\s,;]|[0-9a-f]{7,40}(?![0-9a-f])|[\w.-]*(?:\/[\w.-]+)?#\d+)*[)\]]/;
/// A line longer than this is left as written (its references are read once each, but its links
/// are not).
const LONGEST_LINE = 4000;
/// Stands in for a dropped repeat until the brackets it leaves empty go.
const DROPPED = "\uE000";
/// A code span, a link or an image, which are never rewritten.
const CODE_SPAN = /(`+)[^`\n]*?\1|!?\[[^\]\n]*\]\([^)\n]*\)/g;
const FENCE_RE = /^ {0,3}(`{3,}|~{3,})/;
const SPACE_CHAR_RE = /\s/;
const SEP_CHAR_RE = /[\s,;/|=·•—–-]/;
const BRACKET_SEP_RE = /[\s,;]/;
const EMPTY_BRACKETS_RE = /\s*\(\s*(?:\uE000[\s,;]*)+\)|\s*\[\s*(?:\uE000[\s,;]*)+\]/g;

/** True when `text[from..end)` contains at least two `#[1-9]` sequences (required for any duplicate ref). */
function hasTwoHashDigits(text: string, from: number, end: number): boolean {
  let count = 0;
  let pos = text.indexOf("#", from);
  while (pos >= 0 && pos + 1 < end) {
    const next = text.charCodeAt(pos + 1);
    if (next >= 49 && next <= 57) {
      count += 1;
      if (count >= 2) return true;
    }
    pos = text.indexOf("#", pos + 1);
  }
  return false;
}

function fenceMarkerAt(text: string, start: number, end: number): string | undefined {
  let p = start;
  const maxIndent = start + 3 < end ? start + 3 : end;
  while (p < maxIndent && text.charCodeAt(p) === 32) p += 1;
  if (p + 2 >= end) return undefined;
  const ch = text.charCodeAt(p);
  if (ch !== 96 && ch !== 126) return undefined;
  let q = p + 1;
  while (q < end && text.charCodeAt(q) === ch) q += 1;
  return q - p >= 3 ? text.slice(p, q) : undefined;
}

/// `text` without the second spelling of a reference written twice in a row. `repository` is the
/// one a bare `#N` means (the transcript's).
export function dedupeReferences(text: string, repository?: string): string {
  const len = text.length;
  if (!hasTwoHashDigits(text, 0, len)) return text;
  let open: string | undefined;
  let out: string[] | null = null;
  let copiedUntil = 0;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const marker = fenceMarkerAt(text, start, end);
    let fenced: boolean;
    if (open === undefined) {
      open = marker;
      fenced = marker !== undefined;
    } else {
      const closes =
        marker !== undefined &&
        marker.charCodeAt(0) === open.charCodeAt(0) &&
        marker.length >= open.length &&
        text.slice(start, end).trim() === marker;
      open = closes ? undefined : open;
      fenced = true;
    }
    if (!fenced && end - start <= LONGEST_LINE && hasTwoHashDigits(text, start, end)) {
      const line = text.slice(start, end);
      const next = dedupeLine(line, repository);
      if (next !== line) {
        if (out === null) out = [];
        if (start > copiedUntil) out.push(text.slice(copiedUntil, start));
        out.push(next);
        copiedUntil = end;
      }
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  if (out === null) return text;
  if (copiedUntil < len) out.push(text.slice(copiedUntil));
  return out.join("");
}

/// A fenced block's state after `line`, given the fence that opened the block it is in (`open`, its
/// marker: "```", "~~~~"): the fence still open after it, and whether `line` is fenced (a fence's
/// own lines included). Only a fence of the same character, at least as long, with nothing after
/// it, closes the block (CommonMark).
export function fenceStep(line: string, open: string | undefined): { open: string | undefined; fenced: boolean } {
  const marker = FENCE_RE.exec(line)?.[1];
  if (open === undefined) return { open: marker, fenced: marker !== undefined };
  const closes =
    marker !== undefined && marker[0] === open[0] && marker.length >= open.length && line.trim() === marker;
  return { open: closes ? undefined : open, fenced: true };
}

function dedupeLine(line: string, repository?: string): string {
  if (line.length > LONGEST_LINE || line.includes(DROPPED)) return line;
  // Code and links are never read: blanked to the same length, so every index still fits the
  // line, with a mark `BETWEEN` refuses, so a reference after one is never a repeat.
  const prose =
    line.includes("`") || line.includes("[") ? line.replace(CODE_SPAN, (span) => "\u0000".repeat(span.length)) : line;
  if (!hasTwoHashDigits(prose, 0, prose.length)) return line;
  const refs = githubReferences(prose, repository, "pull", true);
  if (refs.length < 2) return line;
  const drop: { start: number; end: number }[] = [];
  // The last mention of each reference so far.
  const last = new Map<string, (typeof refs)[number]>();
  for (const ref of refs) {
    const key = (ref.href || ref.text).toLowerCase();
    const before = last.get(key);
    last.set(key, ref);
    if (!before || !BETWEEN.test(prose.slice(before.end, ref.start))) continue;
    // In brackets by itself ("o/r#1 (#1)", "#5 [o/r#5]"), the brackets go with it.
    const wrap = line[ref.start - 1];
    if ((wrap === "(" && line[ref.end] === ")") || (wrap === "[" && line[ref.end] === "]")) {
      let start = ref.start - 1;
      while (start > before.end && SPACE_CHAR_RE.test(line[start - 1]!)) start--;
      push(drop, start, ref.end + 1);
      continue;
    }
    // Its separator before it goes too, unless that opens a bracket ("#1 (o/r#1, abc1234)").
    let start = ref.start;
    let end = ref.end;
    while (start > before.end && SEP_CHAR_RE.test(line[start - 1]!)) start--;
    if (line[start - 1] === "(" || line[start - 1] === "[") {
      if (!BRACKET_REST.test(prose.slice(ref.end))) continue;
      while (end < line.length && BRACKET_SEP_RE.test(line[end]!)) end++;
    }
    push(drop, start, end);
  }
  if (!drop.length) return line;
  let out = "";
  let at = 0;
  for (const range of drop) {
    out += line.slice(at, range.start) + DROPPED;
    at = range.end;
  }
  out += line.slice(at);
  // Brackets left empty by the repeats they held go too ("#1 (o/r#1, #1)" is "#1"); an empty
  // bracket the agent wrote (`f()`) stays.
  return out.replace(EMPTY_BRACKETS_RE, "").replaceAll(DROPPED, "");
}

/// Adds a range to drop after the ones before it, never overlapping them.
function push(drop: { start: number; end: number }[], start: number, end: number): void {
  const after = drop.at(-1)?.end ?? 0;
  if (end > Math.max(start, after)) drop.push({ start: Math.max(start, after), end });
}

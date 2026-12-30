// A pull request an agent's message names twice in a row, written two ways ("MERGED #23825
// (4c656ea8) manaflow-ai/cmux#23825 — …"), draws as one chip (IncomingMessageCard.tsx): the second
// spelling goes when only spaces, punctuation and commit SHAs stand between the two. A later
// mention in another sentence ("… and #23825 needs a rebase") is the agent's words and stays.
import { githubReferences } from "../../../githubReferences";

/// A line longer than this is left as written (its references are read once each, but its links
/// are not).
const LONGEST_LINE = 4000;
/// Stands in for a dropped repeat until the brackets it leaves empty go.
const DROPPED = "\uE000";
/// A code span, a link or an image, which are never rewritten.
const CODE_SPAN = /(`+)[^`\n]*?\1|!?\[[^\]\n]*\]\([^)\n]*\)/g;
const SPACE_CHAR_RE = /\s/;
const EMPTY_BRACKETS_RE = /\s*\(\s*(?:\uE000[\s,;]*)+\)|\s*\[\s*(?:\uE000[\s,;]*)+\]/g;

function isWsChar(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return SPACE_CHAR_RE.test(text[index]!);
}

function isHexLower(c: number): boolean {
  return (c >= 48 && c <= 57) || (c >= 97 && c <= 102);
}

function isDigit(c: number): boolean {
  return c >= 48 && c <= 57;
}

function isRefWordChar(c: number): boolean {
  return (
    (c >= 97 && c <= 122) ||
    (c >= 65 && c <= 90) ||
    (c >= 48 && c <= 57) ||
    c === 95 || // _
    c === 46 || // .
    c === 45 // -
  );
}

function isSepChar(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) {
    return c === 44 || c === 59 || c === 47 || c === 124 || c === 61 || c === 45; // , ; / | = -
  }
  if (c === 0x00b7 || c === 0x2022 || c === 0x2014 || c === 0x2013) return true; // · • — –
  return SPACE_CHAR_RE.test(text[index]!);
}

function isBracketSepChar(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return c === 44 || c === 59; // , ;
  return SPACE_CHAR_RE.test(text[index]!);
}

function isBetweenSepChar(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) {
    return (
      c === 44 || // ,
      c === 59 || // ;
      c === 58 || // :
      c === 40 || // (
      c === 41 || // )
      c === 91 || // [
      c === 93 || // ]
      c === 47 || // /
      c === 124 || // |
      c === 61 || // =
      c === 45 // -
    );
  }
  if (c === 0x00b7 || c === 0x2022 || c === 0x2014 || c === 0x2013) return true; // · • — –
  return SPACE_CHAR_RE.test(text[index]!);
}

/// What may stand between two spellings of one reference: spaces, brackets, separators and SHAs.
/// A SHA is a whole run of hex digits, so a long run is read one way only (never split in two).
function isValidBetween(prose: string, start: number, end: number): boolean {
  let i = start;
  while (i < end) {
    if (isBetweenSepChar(prose, i)) {
      i += 1;
      continue;
    }
    if (isHexLower(prose.charCodeAt(i))) {
      const hexStart = i;
      i += 1;
      while (i < end && isHexLower(prose.charCodeAt(i))) i += 1;
      const hexLen = i - hexStart;
      if (hexLen < 7 || hexLen > 40) return false;
      continue;
    }
    return false;
  }
  return true;
}

/// What may follow a repeat that opens a bracket, up to its close: separators, SHAs and other
/// references ("#1 (o/r#1, abc1234, #1)"); words after it ("#5 (#5 broke main)") make it the
/// agent's own.
function isValidBracketRest(prose: string, from: number): boolean {
  const len = prose.length;
  let i = from;
  while (i < len) {
    const c = prose.charCodeAt(i);
    if (c === 41 || c === 93) return true; // ) or ]
    if (isBracketSepChar(prose, i)) {
      i += 1;
      continue;
    }
    if (c === 35) {
      // #\d+
      if (i + 1 >= len || !isDigit(prose.charCodeAt(i + 1))) return false;
      i += 2;
      while (i < len && isDigit(prose.charCodeAt(i))) i += 1;
      continue;
    }
    if (c === 47) {
      // /[\w.-]+#\d+
      let j = i + 1;
      while (j < len && isRefWordChar(prose.charCodeAt(j))) j += 1;
      if (j === i + 1 || j + 1 >= len || prose.charCodeAt(j) !== 35 || !isDigit(prose.charCodeAt(j + 1))) return false;
      i = j + 2;
      while (i < len && isDigit(prose.charCodeAt(i))) i += 1;
      continue;
    }
    if (isRefWordChar(c)) {
      const runStart = i;
      let allHex = isHexLower(c);
      i += 1;
      while (i < len && isRefWordChar(prose.charCodeAt(i))) {
        if (allHex && !isHexLower(prose.charCodeAt(i))) allHex = false;
        i += 1;
      }
      if (i < len) {
        const next = prose.charCodeAt(i);
        if (next === 35 && i + 1 < len && isDigit(prose.charCodeAt(i + 1))) {
          i += 2;
          while (i < len && isDigit(prose.charCodeAt(i))) i += 1;
          continue;
        }
        if (next === 47) {
          let j = i + 1;
          while (j < len && isRefWordChar(prose.charCodeAt(j))) j += 1;
          if (j > i + 1 && j + 1 < len && prose.charCodeAt(j) === 35 && isDigit(prose.charCodeAt(j + 1))) {
            i = j + 2;
            while (i < len && isDigit(prose.charCodeAt(i))) i += 1;
            continue;
          }
          return false;
        }
      }
      const runLen = i - runStart;
      if (allHex && runLen >= 7 && runLen <= 40) continue;
      return false;
    }
    return false;
  }
  return false;
}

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

function isClosingFence(text: string, start: number, end: number, open: string): boolean {
  let p = start;
  const maxIndent = start + 3 < end ? start + 3 : end;
  while (p < maxIndent && text.charCodeAt(p) === 32) p += 1;
  if (p + open.length > end) return false;
  const openChar = open.charCodeAt(0);
  if (text.charCodeAt(p) !== openChar) return false;
  let q = p + 1;
  while (q < end && text.charCodeAt(q) === openChar) q += 1;
  if (q - p < open.length) return false;
  for (let i = q; i < end; i += 1) {
    if (!isWsChar(text, i)) return false;
  }
  return true;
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
    let fenced: boolean;
    if (open === undefined) {
      const marker = fenceMarkerAt(text, start, end);
      open = marker;
      fenced = marker !== undefined;
    } else {
      if (isClosingFence(text, start, end, open)) open = undefined;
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
  const len = line.length;
  if (len < 3) return { open, fenced: open !== undefined };
  const c0 = line.charCodeAt(0);
  if (c0 !== 32 && c0 !== 96 && c0 !== 126) return { open, fenced: open !== undefined };
  if (open === undefined) {
    const marker = fenceMarkerAt(line, 0, len);
    return { open: marker, fenced: marker !== undefined };
  }
  return { open: isClosingFence(line, 0, len, open) ? undefined : open, fenced: true };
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
  // Fast path when a line holds exactly two references (the dominant duplicate-ref case):
  // avoids allocating a Map when checking whether the two references match.
  let twoMatch = false;
  if (refs.length === 2) {
    const k0 = refs[0]!.href || refs[0]!.text;
    const k1 = refs[1]!.href || refs[1]!.text;
    if (k0 !== k1 && k0.toLowerCase() !== k1.toLowerCase()) return line;
    if (!isValidBetween(prose, refs[0]!.end, refs[1]!.start)) return line;
    twoMatch = true;
  }
  const drop: { start: number; end: number }[] = [];
  // The last mention of each reference so far.
  const last = twoMatch ? undefined : new Map<string, (typeof refs)[number]>();
  const startIdx = twoMatch ? 1 : 0;
  for (let i = startIdx; i < refs.length; i += 1) {
    const ref = refs[i]!;
    let before: (typeof refs)[number] | undefined;
    if (twoMatch) {
      before = refs[0]!;
    } else {
      const key = (ref.href || ref.text).toLowerCase();
      before = last!.get(key);
      last!.set(key, ref);
      if (!before || !isValidBetween(prose, before.end, ref.start)) continue;
    }
    // In brackets by itself ("o/r#1 (#1)", "#5 [o/r#5]"), the brackets go with it.
    const wrap = ref.start > 0 ? line.charCodeAt(ref.start - 1) : -1;
    const afterChar = ref.end < line.length ? line.charCodeAt(ref.end) : -1;
    if ((wrap === 40 && afterChar === 41) || (wrap === 91 && afterChar === 93)) {
      let start = ref.start - 1;
      while (start > before.end && isWsChar(line, start - 1)) start -= 1;
      push(drop, start, ref.end + 1);
      continue;
    }
    // Its separator before it goes too, unless that opens a bracket ("#1 (o/r#1, abc1234)").
    let start = ref.start;
    let end = ref.end;
    while (start > before.end && isSepChar(line, start - 1)) start -= 1;
    const prevCode = start > 0 ? line.charCodeAt(start - 1) : -1;
    if (prevCode === 40 || prevCode === 91) {
      if (!isValidBracketRest(prose, ref.end)) continue;
      while (end < line.length && isBracketSepChar(line, end)) end += 1;
    }
    push(drop, start, end);
  }
  if (!drop.length) return line;
  const hasBrackets = line.includes("(") || line.includes("[");
  let out = "";
  let at = 0;
  if (!hasBrackets) {
    for (let i = 0; i < drop.length; i += 1) {
      const range = drop[i]!;
      out += line.slice(at, range.start);
      at = range.end;
    }
    return out + line.slice(at);
  }
  for (let i = 0; i < drop.length; i += 1) {
    const range = drop[i]!;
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
  const after = drop.length > 0 ? drop[drop.length - 1]!.end : 0;
  const from = start > after ? start : after;
  if (end > from) drop.push({ start: from, end });
}

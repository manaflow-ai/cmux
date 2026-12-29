import { intl } from "./intl";
// Whether the engine has a segmenter is read as the module loads; the segmenter itself is made later.
const hasSegmenter = typeof Intl !== "undefined" && typeof Intl.Segmenter === "function";

function makeSegmenter(): Intl.Segmenter | undefined {
  try {
    return hasSegmenter ? intl.Segmenter(undefined, { granularity: "grapheme" }) : undefined;
  } catch {
    return undefined;
  }
}

// Made on the first initials, not while the pane's modules evaluate ahead of its handshake: the
// first grapheme segmenter a page makes loads the engine's break data, the agent pane's largest
// single cost in module evaluation (scripts/measure/pane-handshake-eval.mjs --profile).
let segmenter: Intl.Segmenter | undefined;
let made = false;

const NON_ASCII_SPACE = /\s/;

function getSegmenter(): Intl.Segmenter | undefined {
  if (!made) {
    made = true;
    segmenter = makeSegmenter();
  }
  return segmenter;
}

function isSpaceAt(text: string, index: number): boolean {
  const code = text.charCodeAt(index);
  if (code < 0x80) return code === 32 || (code >= 9 && code <= 13);
  return NON_ASCII_SPACE.test(text[index]!);
}

/** Whole graphemes when supported; otherwise code points, never split surrogate pairs. */
export function graphemePrefix(text: string, count: number): string {
  const len = text.length;
  if (count <= 0 || len === 0) return "";
  let i = 0;
  let taken = 0;
  while (i < len && taken < count) {
    const code = text.charCodeAt(i);
    if (code >= 0x80) break;
    const next = i + 1 < len ? text.charCodeAt(i + 1) : 0;
    if (next >= 0x80 || (code === 13 && next === 10)) break;
    i += 1;
    taken += 1;
  }
  if (taken === count || i === len) return i === len ? text : text.slice(0, i);
  const seg = getSegmenter();
  if (seg) {
    let remaining = count;
    let end = 0;
    for (const part of seg.segment(text)) {
      if (remaining-- <= 0) break;
      end = part.index + part.segment.length;
    }
    return end === len ? text : text.slice(0, end);
  }
  let idx = 0;
  let remaining = count;
  while (idx < len && remaining > 0) {
    const cp = text.codePointAt(idx)!;
    idx += cp > 0xffff ? 2 : 1;
    remaining -= 1;
  }
  return idx === len ? text : text.slice(0, idx);
}

function firstGraphemeInSlice(text: string, start: number, end: number): string {
  const code = text.charCodeAt(start);
  if (code < 0x80) {
    if (start + 1 >= end) return text[start]!;
    const next = text.charCodeAt(start + 1);
    if (next < 0x80 && !(code === 13 && next === 10)) return text[start]!;
  }
  return graphemePrefix(text.slice(start, end), 1);
}

/** Up to two initials; callers choose whether to limit before or after uppercasing. */
export function initials(name: string, count = 2): string {
  if (count === 0) return "";
  const len = name.length;
  let i = 0;
  while (i < len && isSpaceAt(name, i)) i += 1;
  if (i >= len) return count >= 1 ? "?" : "";
  const w0Start = i;
  while (i < len && !isSpaceAt(name, i)) i += 1;
  const w0End = i;
  while (i < len && isSpaceAt(name, i)) i += 1;
  if (i < len) {
    const w1Start = i;
    while (i < len && !isSpaceAt(name, i)) i += 1;
    const w1End = i;
    if (count >= 2) {
      return (firstGraphemeInSlice(name, w0Start, w0End) + firstGraphemeInSlice(name, w1Start, w1End)).toUpperCase();
    }
    if (count === 1 || count === -1) {
      return firstGraphemeInSlice(name, w0Start, w0End).toUpperCase();
    }
    return "";
  }
  if (count === 1) return firstGraphemeInSlice(name, w0Start, w0End).toUpperCase();
  const word = w0Start === 0 && w0End === len ? name : name.slice(w0Start, w0End);
  if (count >= 2) return graphemePrefix(word, 2).toUpperCase();
  if (count === -1) {
    const first = graphemePrefix(word, 1);
    return first.length < word.length ? first.toUpperCase() : "";
  }
  return "";
}

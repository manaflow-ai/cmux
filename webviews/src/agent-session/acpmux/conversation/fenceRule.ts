// The fence rule Markdown.tsx parses by, for the streaming helpers (safeTail.ts,
// incrementalMarkdown.ts) that follow a reply's fences line by line: a fence opens on three or more
// backticks and an info string without backticks, and closes on a line of nothing but at least as
// many. A reply that quotes Markdown opens with four to show its own three, so a line of three
// inside it is code, and "```x``` y" opens nothing.

/** Exact match for JavaScript RegExp `\s` across all BMP code points. */
export function isJsWhitespace(code: number): boolean {
  if (code <= 32) return code === 32 || (code >= 9 && code <= 13);
  if (code < 160) return false;
  return (
    code === 0x00a0 ||
    code === 0x1680 ||
    (code >= 0x2000 && code <= 0x200a) ||
    code === 0x2028 ||
    code === 0x2029 ||
    code === 0x202f ||
    code === 0x205f ||
    code === 0x3000 ||
    code === 0xfeff
  );
}

/** Zero-allocation span variant of `fenceStep` operating on `source.slice(start, end)`. */
export function fenceStepSpan(open: number, source: string, start: number, end: number): number {
  let i = start;
  while (i < end) {
    const c = source.charCodeAt(i);
    if (c === 32 || c === 9) {
      i += 1;
      continue;
    }
    if (c > 32 && c < 160) break;
    if (!isJsWhitespace(c)) break;
    i += 1;
  }
  if (open === 0) {
    if (i + 2 >= end || source.charCodeAt(i) !== 96) return 0;
    if (source.charCodeAt(i + 1) !== 96 || source.charCodeAt(i + 2) !== 96) return 0;
    const tickStart = i;
    i += 3;
    while (i < end && source.charCodeAt(i) === 96) i += 1;
    const nextTick = source.indexOf("`", i);
    return nextTick >= 0 && nextTick < end ? 0 : i - tickStart;
  }
  if (i + open > end || source.charCodeAt(i) !== 96) return open;
  const tickStart = i;
  while (i < end && source.charCodeAt(i) === 96) i += 1;
  if (i - tickStart < open) return open;
  while (i < end) {
    const c = source.charCodeAt(i);
    if (c !== 32 && c !== 9 && !isJsWhitespace(c)) return open;
    i += 1;
  }
  return 0;
}

/** The fence after `line`: `open` is the length of the fence the line starts in (0 outside one),
 * and the result is the length of the fence it leaves open (0 outside one). */
export function fenceStep(open: number, line: string): number {
  const len = line.length;
  if (len < 3) return open;
  // Fast reject when the first character is non-whitespace and not a backtick.
  const c0 = line.charCodeAt(0);
  if (c0 > 32 && c0 < 160 && c0 !== 96) return open;
  return fenceStepSpan(open, line, 0, len);
}

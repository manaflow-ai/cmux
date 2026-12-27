// The fence rule Markdown.tsx parses by, for the streaming helpers (safeTail.ts,
// incrementalMarkdown.ts) that follow a reply's fences line by line: a fence opens on three or more
// backticks and an info string without backticks, and closes on a line of nothing but at least as
// many. A reply that quotes Markdown opens with four to show its own three, so a line of three
// inside it is code, and "```x``` y" opens nothing.

const OPENER = /^\s*(`{3,})([^\s`]*)[^`]*$/;
const CLOSE_FALLBACK_CACHE_LIMIT = 64;
const CLOSE_FALLBACK_CACHE = new Map<number, RegExp>();

function closeFallbackRegex(open: number): RegExp {
  const existing = CLOSE_FALLBACK_CACHE.get(open);
  if (existing !== undefined) {
    CLOSE_FALLBACK_CACHE.delete(open);
    CLOSE_FALLBACK_CACHE.set(open, existing);
    return existing;
  }
  const re = new RegExp("^\\s*`{" + open + ",}\\s*$");
  if (CLOSE_FALLBACK_CACHE.size >= CLOSE_FALLBACK_CACHE_LIMIT) {
    const oldest = CLOSE_FALLBACK_CACHE.keys().next().value;
    if (oldest !== undefined) CLOSE_FALLBACK_CACHE.delete(oldest);
  }
  CLOSE_FALLBACK_CACHE.set(open, re);
  return re;
}

function isAsciiWs(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13 || code === 11 || code === 12;
}

function closesBacktickFence(open: number, line: string): boolean {
  const len = line.length;
  let i = 0;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c >= 128) return closeFallbackRegex(open).test(line);
    if (!isAsciiWs(c)) break;
    i += 1;
  }
  const tickStart = i;
  while (i < len && line.charCodeAt(i) === 96) i += 1;
  if (i - tickStart < open) return false;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c >= 128) return closeFallbackRegex(open).test(line);
    if (!isAsciiWs(c)) return false;
    i += 1;
  }
  return true;
}

/** The fence after `line`: `open` is the length of the fence the line starts in (0 outside one),
 * and the result is the length of the fence it leaves open (0 outside one). */
export function fenceStep(open: number, line: string): number {
  if (open === 0) {
    if (line.indexOf("```") < 0) return 0;
    return OPENER.exec(line)?.[1]!.length ?? 0;
  }
  return closesBacktickFence(open, line) ? 0 : open;
}

const NON_ASCII_SPACE = /\s/;

function isAsciiSpace(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

function isSpaceAt(text: string, index: number): boolean {
  const code = text.charCodeAt(index);
  return isAsciiSpace(code) || (code >= 0x80 && NON_ASCII_SPACE.test(text[index]!));
}

function sliceAfterLastSlash(text: string, start: number, end: number): string {
  for (let i = end - 1; i >= start; i -= 1) {
    if (text.charCodeAt(i) === 47) return text.slice(i + 1, end);
  }
  return text.slice(start, end);
}

function parseJscFrame(text: string, start: number, end: number): string | null {
  const at = text.indexOf("@", start);
  if (at < 0 || at >= end) return null;
  for (let i = start; i < at; i += 1) {
    if (isSpaceAt(text, i)) return null;
  }
  const restStart = at + 1;
  let p = end - 1;
  let colDigits = 0;
  while (p >= restStart && text.charCodeAt(p) >= 48 && text.charCodeAt(p) <= 57) {
    p -= 1;
    colDigits += 1;
  }
  if (colDigits === 0 || p < restStart || text.charCodeAt(p) !== 58) return null;
  p -= 1;
  let lineDigits = 0;
  while (p >= restStart && text.charCodeAt(p) >= 48 && text.charCodeAt(p) <= 57) {
    p -= 1;
    lineDigits += 1;
  }
  if (lineDigits === 0 || p <= restStart || text.charCodeAt(p) !== 58) return null;
  const where = sliceAfterLastSlash(text, restStart, end);
  return at > start ? `${text.slice(start, at)}@${where}` : where;
}

function parseV8Frame(text: string, start: number, end: number): string | null {
  const len = end - start;
  if (
    len < 4 ||
    text.charCodeAt(start) !== 97 ||
    text.charCodeAt(start + 1) !== 116 ||
    text.charCodeAt(start + 2) !== 32
  ) {
    return null;
  }
  const bodyStart = start + 3;
  const paren = text.indexOf(" (", bodyStart);
  if (paren > bodyStart && paren < end) {
    const whereStart = paren + 2;
    const hasClosing = text.charCodeAt(end - 1) === 41;
    const whereEnd = hasClosing && end > whereStart + 1 ? end - 1 : end;
    if (whereEnd > whereStart) {
      return `${text.slice(bodyStart, paren)}@${sliceAfterLastSlash(text, whereStart, whereEnd)}`;
    }
  }
  const whereEnd = text.charCodeAt(end - 1) === 41 && len > 4 ? end - 1 : end;
  return sliceAfterLastSlash(text, bodyStart, whereEnd);
}

/// Stack lines (V8 `at f (url:1:2)`, JSC `f@url:1:2`) as `f@file:1:2`, at most `limit`, on one line.
function frames(stack: string | undefined, limit: number): string[] {
  const out: string[] = [];
  if (!stack || limit <= 0) return out;
  const len = stack.length;
  let pos = 0;
  while (pos <= len) {
    const nl = stack.indexOf("\n", pos);
    let end = nl < 0 ? len : nl;
    let start = pos;
    while (start < end && isSpaceAt(stack, start)) start += 1;
    while (end > start && isSpaceAt(stack, end - 1)) end -= 1;
    if (end > start) {
      const formatted = parseV8Frame(stack, start, end) ?? parseJscFrame(stack, start, end);
      if (formatted !== null) {
        out.push(formatted);
        if (out.length === limit) break;
      }
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  return out;
}

/// The line a caught render error is logged under: what failed, the error's own words, then where,
/// all on its first line. The app's journal keeps a console error's first line and one stack frame
/// (ConsoleErrorCapture.swift), so a component stack logged as its own multi-line argument never
/// reached it: React #185 in Leo's NIGHTLY (2026-11-24) came back with nothing that named the loop.
/// `in` is the component stack (innermost first), `stack` the error's own frames: for an update loop
/// they name the set that looped. Minified names map back through the build's pane.js at those columns.
export function paneFailureLine(error: unknown, componentStack?: string): string {
  const words = error instanceof Error ? error.message : String(error);
  const components = frames(componentStack, 16);
  const stack = error instanceof Error ? frames(error.stack, 12) : [];
  let line = `agent pane render failed: ${words || "no message"}`;
  if (components.length > 0) line += ` | in: ${components.join(" < ")}`;
  if (stack.length > 0) line += ` | stack: ${stack.join(", ")}`;
  return line;
}

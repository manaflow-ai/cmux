// LaTeX delimiter normalization for the Markdown renderer.
import { fenceStepSpan, isJsWhitespace } from "./fenceRule";

const PROSE_BRACKET_RE = /^[A-Za-z'’,]+(?:\s+[A-Za-z'’,]+){2,}[.!?:]?$/;

/** Index of `\` in a trailing `\]\s*$` within `line.slice(from)`, else -1. */
function displayBracketCloseEnd(line: string, from: number): number {
  let end = line.length;
  while (end > from) {
    const c = line.charCodeAt(end - 1);
    if (c === 32 || c === 9) {
      end -= 1;
      continue;
    }
    if (c > 32 && c < 160) break;
    if (!isJsWhitespace(c)) break;
    end -= 1;
  }
  return end - 2 >= from && line.charCodeAt(end - 2) === 92 && line.charCodeAt(end - 1) === 93 ? end - 2 : -1;
}

/**
 * Replies write LaTeX with `\[ … \]` (display) and `\( … \)` (inline) as well as
 * dollars; rewrite display brackets to dollars outside code fences. Inline brackets remain explicit
 * for the inline renderer. A display block may span
 * lines; its lines are joined.
 */
export function normalizeMath(lines: string[]): string[] {
  let out: string[] | null = null;
  let fenced = 0;
  const len = lines.length;
  for (let i = 0; i < len; i += 1) {
    const line = lines[i]!;
    const lineLen = line.length;
    if (lineLen >= 2) {
      // Single leading-whitespace skip serves both fence transitions and `\[` detection.
      let ws = 0;
      const c0 = line.charCodeAt(0);
      if (c0 <= 32 || c0 >= 160) {
        while (ws < lineLen) {
          const c = line.charCodeAt(ws);
          if (c === 32 || c === 9) {
            ws += 1;
            continue;
          }
          if (c > 32 && c < 160) break;
          if (!isJsWhitespace(c)) break;
          ws += 1;
        }
      }
      if (ws < lineLen) {
        const first = line.charCodeAt(ws);
        if (first === 96) {
          fenced = fenceStepSpan(fenced, line, ws, lineLen);
          if (fenced) {
            if (out !== null) out.push(line);
            continue;
          }
        } else if (fenced === 0 && first === 92 && ws + 1 < lineLen && line.charCodeAt(ws + 1) === 91) {
          const sameLineClose = displayBracketCloseEnd(line, ws + 2);
          if (sameLineClose >= 0) {
            const tex = line.slice(ws + 2, sameLineClose).trim();
            // `\[This bracket is escaped.\]` on one line is escaped Markdown brackets around prose,
            // not an equation: three or more plain words with nothing TeX-like.
            if (!PROSE_BRACKET_RE.test(tex)) {
              if (out === null) out = lines.slice(0, i);
              out.push(`${line.slice(0, ws)}$$${tex}$$`);
              continue;
            }
          } else {
            let j = i + 1;
            let closeAt = -1;
            while (j < len) {
              closeAt = displayBracketCloseEnd(lines[j]!, 0);
              if (closeAt >= 0) break;
              j += 1;
            }
            if (closeAt >= 0) {
              let tex = line.slice(ws + 2).trim();
              for (let k = i + 1; k < j; k += 1) {
                const part = lines[k]!.trim();
                if (part) tex = tex ? `${tex} ${part}` : part;
              }
              const lastPart = lines[j]!.slice(0, closeAt).trim();
              if (lastPart) tex = tex ? `${tex} ${lastPart}` : lastPart;
              if (out === null) out = lines.slice(0, i);
              out.push(`${line.slice(0, ws)}$$${tex}$$`);
              i = j;
              continue;
            }
          }
        }
      }
    }
    // Explicit inline \(…\) remains distinct from ambiguous dollar math. The inline renderer
    // parses it directly, so shell exclusions for `$(` and `${` cannot reject grouped TeX.
    if (out !== null) out.push(line);
  }
  return out ?? lines;
}

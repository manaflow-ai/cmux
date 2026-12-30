// A cmux script's tokens for its opened row (CmuxExecDetails.tsx): keywords, strings and template
// literals, numbers and literals, comments and the functions it calls, each in the code color of
// its role (syntax-theme.ts), as a fenced ```js block reads. Synchronous and small, like the Shell
// block's lexer (shellHighlight.ts): a script is a few lines an agent wrote, and the row draws it
// at once, with no highlight worker to wait on. Every character is in exactly one token, in order,
// so the drawn text, its copy and Find in Chat read the script unchanged. It runs once per script
// (the details memoize on it), only while the row is open, and only over the first
// MAX_HIGHLIGHTED_SCRIPT characters; a longer tail draws plain.
import { agentSyntaxColor, SYNTAX_ROLES, type SyntaxRoleName } from "../../../syntax-theme";
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";

export type CodeRole = "keyword" | "string" | "constant" | "comment" | "function" | "attribute";
export type CodeToken = { text: string; role?: CodeRole };

export const MAX_HIGHLIGHTED_SCRIPT = 20_000;

/// Each role's color: the pane's lifted ANSI slot, the default palette behind it.
export const CODE_ROLE_COLOR: Record<CodeRole, string> = Object.fromEntries(
  (["keyword", "string", "constant", "comment", "function", "attribute"] as const).map((role) => [
    role,
    agentSyntaxColor(SYNTAX_ROLES[role satisfies SyntaxRoleName], "dark", "inherit"),
  ]),
) as Record<CodeRole, string>;

// ASCII character-class bitmasks (0..127).
const CF_DIGIT = 1;
const CF_HEX_US = 2;
const CF_IDENT_START = 4;
const CF_IDENT_CONT = 8;
const CF_SPECIAL = 16; // /, ", ', `, ., 0-9, A-Z, a-z, _, $

const CHAR_FLAGS = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1) CHAR_FLAGS[c] = CF_DIGIT | CF_HEX_US | CF_IDENT_CONT | CF_SPECIAL;
for (let c = 65; c <= 90; c += 1) {
  CHAR_FLAGS[c] = CF_IDENT_START | CF_IDENT_CONT | CF_SPECIAL | (c <= 70 ? CF_HEX_US : 0);
}
for (let c = 97; c <= 122; c += 1) {
  CHAR_FLAGS[c] = CF_IDENT_START | CF_IDENT_CONT | CF_SPECIAL | (c <= 102 ? CF_HEX_US : 0);
}
CHAR_FLAGS[95] = CF_HEX_US | CF_IDENT_START | CF_IDENT_CONT | CF_SPECIAL; // _
CHAR_FLAGS[36] = CF_IDENT_START | CF_IDENT_CONT | CF_SPECIAL; // $
CHAR_FLAGS[47]! |= CF_SPECIAL; // /
CHAR_FLAGS[34]! |= CF_SPECIAL; // "
CHAR_FLAGS[39]! |= CF_SPECIAL; // '
CHAR_FLAGS[96]! |= CF_SPECIAL; // `
CHAR_FLAGS[46]! |= CF_SPECIAL; // .

function isJsWhitespace(code: number): boolean {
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

function matchAt(src: string, at: number, word: string): boolean {
  for (let i = 1; i < word.length; i += 1) {
    if (src.charCodeAt(at + i) !== word.charCodeAt(i)) return false;
  }
  return true;
}

/// Zero-alloc classifier for JS keywords and built-in literals in `src[start..start+len)`.
function classifyWord(src: string, start: number, len: number): CodeRole | undefined {
  const c0 = src.charCodeAt(start);
  switch (len) {
    case 2: {
      const c1 = src.charCodeAt(start + 1);
      if (
        (c0 === 105 && (c1 === 102 || c1 === 110)) || // if, in
        (c0 === 100 && c1 === 111) || // do
        (c0 === 111 && c1 === 102) // of
      ) {
        return "keyword";
      }
      return undefined;
    }
    case 3: {
      const c1 = src.charCodeAt(start + 1);
      const c2 = src.charCodeAt(start + 2);
      if (
        (c0 === 102 && c1 === 111 && c2 === 114) || // for
        (c0 === 108 && c1 === 101 && c2 === 116) || // let
        (c0 === 110 && c1 === 101 && c2 === 119) || // new
        (c0 === 116 && c1 === 114 && c2 === 121) || // try
        (c0 === 118 && c1 === 97 && c2 === 114) // var
      ) {
        return "keyword";
      }
      if (c0 === 78 && c1 === 97 && c2 === 78) return "constant"; // NaN
      return undefined;
    }
    case 4:
      if (c0 === 99 && matchAt(src, start, "case")) return "keyword";
      if (c0 === 101 && matchAt(src, start, "else")) return "keyword";
      if (c0 === 116) {
        if (matchAt(src, start, "this")) return "keyword";
        if (matchAt(src, start, "true")) return "constant";
      }
      if (c0 === 118 && matchAt(src, start, "void")) return "keyword";
      if (c0 === 110 && matchAt(src, start, "null")) return "constant";
      return undefined;
    case 5:
      if (c0 === 97) {
        if (matchAt(src, start, "await") || matchAt(src, start, "async")) return "keyword";
      } else if (c0 === 98 && matchAt(src, start, "break")) return "keyword";
      else if (c0 === 99) {
        if (matchAt(src, start, "const") || matchAt(src, start, "catch") || matchAt(src, start, "class")) {
          return "keyword";
        }
      } else if (c0 === 102 && matchAt(src, start, "false")) return "constant";
      else if (c0 === 116 && matchAt(src, start, "throw")) return "keyword";
      else if (c0 === 119 && matchAt(src, start, "while")) return "keyword";
      else if (c0 === 121 && matchAt(src, start, "yield")) return "keyword";
      return undefined;
    case 6:
      if (c0 === 114 && matchAt(src, start, "return")) return "keyword";
      if (c0 === 105 && matchAt(src, start, "import")) return "keyword";
      if (c0 === 101 && matchAt(src, start, "export")) return "keyword";
      if (c0 === 100 && matchAt(src, start, "delete")) return "keyword";
      if (c0 === 115 && matchAt(src, start, "switch")) return "keyword";
      if (c0 === 116 && matchAt(src, start, "typeof")) return "keyword";
      return undefined;
    case 7:
      if (c0 === 100 && matchAt(src, start, "default")) return "keyword";
      if (c0 === 101 && matchAt(src, start, "extends")) return "keyword";
      if (c0 === 102 && matchAt(src, start, "finally")) return "keyword";
      return undefined;
    case 8:
      if (c0 === 102 && matchAt(src, start, "function")) return "keyword";
      if (c0 === 99 && matchAt(src, start, "continue")) return "keyword";
      if (c0 === 73 && matchAt(src, start, "Infinity")) return "constant";
      return undefined;
    case 9:
      if (c0 === 117 && matchAt(src, start, "undefined")) return "constant";
      return undefined;
    case 10:
      if (c0 === 105 && matchAt(src, start, "instanceof")) return "keyword";
      return undefined;
    default:
      return undefined;
  }
}

const JS_CACHE_LIMIT = 128;
const JS_CACHE_MAX_CHARS = 16_384;
export const JS_CACHE_MAX_TOTAL_CHARS = 512_000;
const jsTokenCache = new Map<string, CodeToken[]>();
let jsTokenCacheChars = 0;

registerHiddenCacheTrimmer(() => {
  const dropped = jsTokenCache.size;
  if (dropped === 0) return 0;
  jsTokenCache.clear();
  jsTokenCacheChars = 0;
  return dropped;
});

/** The script's tokens, adjacent ones of one role merged. */
export function jsTokens(source: string): CodeToken[] {
  const len = source.length;
  if (len === 0) return [];
  if (len <= JS_CACHE_MAX_CHARS) {
    const cached = jsTokenCache.get(source);
    if (cached !== undefined) {
      jsTokenCache.delete(source);
      jsTokenCache.set(source, cached);
      return cached;
    }
  }

  const limit = len < MAX_HIGHLIGHTED_SCRIPT ? len : MAX_HIGHLIGHTED_SCRIPT;
  const out: CodeToken[] = [];
  let hasRun = false;
  let runStart = 0;
  let runEnd = 0;
  let runRole: CodeRole | undefined;

  let i = 0;
  while (i < limit) {
    const c = source.charCodeAt(i);
    if (c >= 128 || (CHAR_FLAGS[c]! & CF_SPECIAL) === 0) {
      const start = i;
      i += 1;
      while (i < limit) {
        const d = source.charCodeAt(i);
        if (d < 128 && (CHAR_FLAGS[d]! & CF_SPECIAL) !== 0) break;
        i += 1;
      }
      if (hasRun && runRole === undefined && runEnd === start) {
        runEnd = i;
      } else {
        if (hasRun) {
          out.push(
            runRole
              ? { text: source.slice(runStart, runEnd), role: runRole }
              : { text: source.slice(runStart, runEnd) },
          );
        }
        runStart = start;
        runEnd = i;
        runRole = undefined;
        hasRun = true;
      }
      continue;
    }

    let stop: number;
    let role: CodeRole | undefined;

    if ((CHAR_FLAGS[c]! & CF_IDENT_START) !== 0) {
      let j = i + 1;
      while (j < limit) {
        const d = source.charCodeAt(j);
        if (d < 128 && (CHAR_FLAGS[d]! & CF_IDENT_CONT) !== 0) j += 1;
        else break;
      }
      const wordLen = j - i;
      if (wordLen >= 2 && wordLen <= 10) role = classifyWord(source, i, wordLen);
      if (role === undefined) {
        let k = j;
        while (k < limit && isJsWhitespace(source.charCodeAt(k))) k += 1;
        if (k < limit) {
          const nc = source.charCodeAt(k);
          if (nc === 40 /* ( */) {
            role = "function";
          } else if (nc === 58 /* : */ && (k + 1 >= limit || source.charCodeAt(k + 1) !== 58)) {
            let p = i - 1;
            while (p >= 0 && isJsWhitespace(source.charCodeAt(p))) p -= 1;
            if (p >= 0) {
              const pc = source.charCodeAt(p);
              if (pc === 123 /* { */ || pc === 44 /* , */) role = "attribute";
            }
          }
        }
      }
      stop = j;
    } else if (c === 34 /* " */ || c === 39 /* ' */ || c === 96 /* ` */) {
      const qStr = c === 34 ? '"' : c === 39 ? "'" : "`";
      const rawClose = source.indexOf(qStr, i + 1);
      let bound = rawClose < 0 || rawClose >= limit ? limit : rawClose;
      if (c !== 96) {
        const rawNl = source.indexOf("\n", i + 1);
        if (rawNl >= 0 && rawNl < bound) bound = rawNl;
      }
      const rawEsc = source.indexOf("\\", i + 1);
      if (rawEsc < 0 || rawEsc >= bound) {
        stop = bound < limit ? bound + 1 : limit;
      } else {
        let j = rawEsc;
        if (c === 96) {
          while (j < limit) {
            const ch = source.charCodeAt(j);
            if (ch === 96) break;
            j += ch === 92 ? 2 : 1;
          }
        } else {
          while (j < limit) {
            const ch = source.charCodeAt(j);
            if (ch === c || ch === 10) break;
            j += ch === 92 ? 2 : 1;
          }
        }
        stop = j + 1 < limit ? j + 1 : limit;
      }
      role = "string";
    } else if (
      (CHAR_FLAGS[c]! & CF_DIGIT) !== 0 ||
      (c === 46 /* . */ && i + 1 < limit && source.charCodeAt(i + 1) >= 48 && source.charCodeAt(i + 1) <= 57)
    ) {
      let j = i;
      if (c === 46) {
        j = i + 2;
        while (j < limit) {
          const d = source.charCodeAt(j);
          if (d >= 48 && d <= 57) j += 1;
          else break;
        }
      } else {
        let matchedPrefixed = false;
        if (c === 48 && i + 2 < limit) {
          const n1 = source.charCodeAt(i + 1);
          if (n1 === 120 || n1 === 88 || n1 === 98 || n1 === 66 || n1 === 111 || n1 === 79) {
            const n2 = source.charCodeAt(i + 2);
            if (n2 < 128 && (CHAR_FLAGS[n2]! & CF_HEX_US) !== 0) {
              j = i + 3;
              while (j < limit) {
                const d = source.charCodeAt(j);
                if (d < 128 && (CHAR_FLAGS[d]! & CF_HEX_US) !== 0) j += 1;
                else break;
              }
              matchedPrefixed = true;
            }
          }
        }
        if (!matchedPrefixed) {
          j = i + 1;
          while (j < limit) {
            const d = source.charCodeAt(j);
            if ((d >= 48 && d <= 57) || d === 95) j += 1;
            else break;
          }
          if (j < limit && source.charCodeAt(j) === 46) {
            j += 1;
            while (j < limit) {
              const d = source.charCodeAt(j);
              if (d >= 48 && d <= 57) j += 1;
              else break;
            }
          }
          if (j < limit) {
            const ec = source.charCodeAt(j);
            if (ec === 101 || ec === 69) {
              let k = j + 1;
              if (k < limit) {
                const sc = source.charCodeAt(k);
                if (sc === 43 || sc === 45) k += 1;
              }
              if (k < limit) {
                const dc = source.charCodeAt(k);
                if (dc >= 48 && dc <= 57) {
                  k += 1;
                  while (k < limit) {
                    const d = source.charCodeAt(k);
                    if (d >= 48 && d <= 57) k += 1;
                    else break;
                  }
                  j = k;
                }
              }
            }
          }
        }
      }
      if (j < limit && source.charCodeAt(j) === 110 /* n */) j += 1;
      stop = j;
      role = "constant";
    } else if (c === 47 /* / */ && i + 1 < limit) {
      const next = source.charCodeAt(i + 1);
      if (next === 47 /* / */) {
        const end = source.indexOf("\n", i);
        stop = end < 0 || end > limit ? limit : end;
        role = "comment";
      } else if (next === 42 /* * */) {
        const end = source.indexOf("*/", i + 2);
        stop = end < 0 || end + 2 > limit ? limit : end + 2;
        role = "comment";
      } else {
        stop = i + 1;
      }
    } else {
      stop = i + 1;
    }

    if (hasRun && runRole === role && runEnd === i) {
      runEnd = stop;
    } else {
      if (hasRun) {
        out.push(
          runRole ? { text: source.slice(runStart, runEnd), role: runRole } : { text: source.slice(runStart, runEnd) },
        );
      }
      runStart = i;
      runEnd = stop;
      runRole = role;
      hasRun = true;
    }
    i = stop;
  }

  if (limit < len) {
    if (hasRun && runRole === undefined && runEnd === limit) {
      runEnd = len;
    } else {
      if (hasRun) {
        out.push(
          runRole ? { text: source.slice(runStart, runEnd), role: runRole } : { text: source.slice(runStart, runEnd) },
        );
      }
      runStart = limit;
      runEnd = len;
      runRole = undefined;
      hasRun = true;
    }
  }
  if (hasRun) {
    out.push(
      runRole ? { text: source.slice(runStart, runEnd), role: runRole } : { text: source.slice(runStart, runEnd) },
    );
  }

  if (len <= JS_CACHE_MAX_CHARS) {
    if (!jsTokenCache.has(source)) jsTokenCacheChars += len;
    jsTokenCache.set(source, out);
    while (
      jsTokenCache.size > JS_CACHE_LIMIT ||
      (jsTokenCache.size > 1 && jsTokenCacheChars > JS_CACHE_MAX_TOTAL_CHARS)
    ) {
      const oldest = jsTokenCache.keys().next().value;
      if (oldest === undefined) break;
      jsTokenCache.delete(oldest);
      jsTokenCacheChars = Math.max(0, jsTokenCacheChars - oldest.length);
    }
  }
  return out;
}

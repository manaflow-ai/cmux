// A shell command's tokens for its Shell block (ShellBlock.tsx): the command name, its flags, quoted
// strings, operators (pipes, `&&`, redirections), variables and `$(…)`, keywords, numbers and
// comments, each in the code color of its role (syntax-theme.ts), as a fenced ```bash block reads.
// Every character of the command is in exactly one token, in order, so the drawn text, its copy and
// Find in Chat read the command unchanged. It runs once per command string (ShellCommand is memoized
// on it), never per streamed chunk of the output under it, and only over the first
// MAX_HIGHLIGHTED_COMMAND characters: a longer tail (a heredoc that writes a big file) draws plain.
import { agentSyntaxColor, SYNTAX_ROLES, type SyntaxRoleName } from "../../../syntax-theme";
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";

export type ShellRole = "command" | "flag" | "string" | "operator" | "variable" | "keyword" | "number" | "comment";
export type ShellToken = { text: string; role?: ShellRole };

/// The longest command head that is tokenized; the rest is one plain token.
export const MAX_HIGHLIGHTED_COMMAND = 20_000;

/// Each shell role's code role: the command as a function call, operators and keywords as keywords,
/// flags as attributes, variables as types (cyan, apart from plain text), as Shiki's shellscript
/// grammar and our token rules color them.
const CODE_ROLE: Record<ShellRole, SyntaxRoleName> = {
  command: "function",
  flag: "attribute",
  string: "string",
  operator: "keyword",
  variable: "type",
  keyword: "keyword",
  number: "constant",
  comment: "comment",
};

/// A role's color: the pane's lifted ANSI slot (`--agent-ansi-N`), the default palette behind it.
/// The slots these roles take are the same in the light and dark defaults.
export const SHELL_ROLE_COLOR: Record<ShellRole, string> = Object.fromEntries(
  Object.entries(CODE_ROLE).map(([role, code]) => [role, agentSyntaxColor(SYNTAX_ROLES[code], "dark", "inherit")]),
) as Record<ShellRole, string>;

// ASCII character-class bitmasks (0..127).
const SF_BREAK = 1; // /[\s|&;()<>]/
const SF_WORD = 2; // /[A-Za-z0-9_]/
const SF_VAR_START = 4; // /[A-Za-z_]/
const SF_VAR_SPECIAL = 8; // /[0-9?#@*!$-]/
const SF_EXP_START = 16; // /[({'A-Za-z_0-9?#@*!$-]/
const SF_HEREDOC_DELIM = 32; // /[\w.-]/
const SF_INNER = 64; // \ ' " ` $

const SHELL_CHAR = new Uint8Array(128);
for (const c of [9, 10, 11, 12, 13, 32, 124, 38, 59, 40, 41, 60, 62]) SHELL_CHAR[c]! |= SF_BREAK;
for (let c = 48; c <= 57; c += 1) {
  SHELL_CHAR[c]! |= SF_WORD | SF_VAR_SPECIAL | SF_EXP_START | SF_HEREDOC_DELIM;
}
for (let c = 65; c <= 90; c += 1) {
  SHELL_CHAR[c]! |= SF_WORD | SF_VAR_START | SF_EXP_START | SF_HEREDOC_DELIM;
}
for (let c = 97; c <= 122; c += 1) {
  SHELL_CHAR[c]! |= SF_WORD | SF_VAR_START | SF_EXP_START | SF_HEREDOC_DELIM;
}
SHELL_CHAR[95]! |= SF_WORD | SF_VAR_START | SF_EXP_START | SF_HEREDOC_DELIM; // _
SHELL_CHAR[45]! |= SF_VAR_SPECIAL | SF_EXP_START | SF_HEREDOC_DELIM; // -
SHELL_CHAR[46]! |= SF_HEREDOC_DELIM; // .
for (const c of [63, 35, 64, 42, 33, 36]) SHELL_CHAR[c]! |= SF_VAR_SPECIAL | SF_EXP_START; // ? # @ * ! $
for (const c of [40, 123, 39]) SHELL_CHAR[c]! |= SF_EXP_START; // ( { '
for (const c of [92, 39, 34, 96, 36]) SHELL_CHAR[c]! |= SF_INNER; // \ ' " ` $

function isUnicodeWhitespace(code: number): boolean {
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

function isWhitespace(code: number): boolean {
  if (code <= 32) return code === 32 || (code >= 9 && code <= 13);
  return code >= 160 && isUnicodeWhitespace(code);
}

function matchAt(src: string, at: number, word: string): boolean {
  for (let i = 1; i < word.length; i += 1) {
    if (src.charCodeAt(at + i) !== word.charCodeAt(i)) return false;
  }
  return true;
}

// Zero-alloc keyword classification: 0 = not keyword, 1 = keyword keeping commandAt, 2 = NAMING keyword.
function classifyKeyword(src: string, at: number, len: number): number {
  const c0 = src.charCodeAt(at);
  switch (len) {
    case 1:
      return c0 === 33 || c0 === 123 || c0 === 125 ? 1 : 0; // ! { }
    case 2: {
      const c1 = src.charCodeAt(at + 1);
      if (c0 === 105 && c1 === 110) return 2; // in (NAMING)
      if (
        (c0 === 105 && c1 === 102) || // if
        (c0 === 102 && c1 === 105) || // fi
        (c0 === 100 && c1 === 111) || // do
        (c0 === 91 && c1 === 91) || // [[
        (c0 === 93 && c1 === 93) // ]]
      ) {
        return 1;
      }
      return 0;
    }
    case 3:
      return c0 === 102 && src.charCodeAt(at + 1) === 111 && src.charCodeAt(at + 2) === 114 ? 2 : 0; // for (NAMING)
    case 4:
      if (c0 === 99 && matchAt(src, at, "case")) return 2; // case (NAMING)
      if (c0 === 116 && (matchAt(src, at, "then") || matchAt(src, at, "time"))) return 1;
      if (c0 === 101 && (matchAt(src, at, "else") || matchAt(src, at, "elif") || matchAt(src, at, "esac"))) return 1;
      if (c0 === 100 && matchAt(src, at, "done")) return 1;
      return 0;
    case 5:
      if ((c0 === 119 && matchAt(src, at, "while")) || (c0 === 117 && matchAt(src, at, "until"))) return 1;
      return 0;
    case 6:
      return c0 === 115 && matchAt(src, at, "select") ? 2 : 0; // select (NAMING)
    case 8:
      return c0 === 102 && matchAt(src, at, "function") ? 2 : 0; // function (NAMING)
    default:
      return 0;
  }
}

/// Zero-alloc check for PREFIXES (`sudo exec command builtin nohup xargs env time nice`).
function isPrefixCommand(src: string, at: number, len: number): boolean {
  const c0 = src.charCodeAt(at);
  switch (len) {
    case 3:
      return c0 === 101 && src.charCodeAt(at + 1) === 110 && src.charCodeAt(at + 2) === 118; // env
    case 4:
      return (
        (c0 === 115 && matchAt(src, at, "sudo")) ||
        (c0 === 101 && matchAt(src, at, "exec")) ||
        (c0 === 110 && matchAt(src, at, "nice")) ||
        (c0 === 116 && matchAt(src, at, "time"))
      );
    case 5:
      return (c0 === 110 && matchAt(src, at, "nohup")) || (c0 === 120 && matchAt(src, at, "xargs"));
    case 7:
      return (c0 === 99 && matchAt(src, at, "command")) || (c0 === 98 && matchAt(src, at, "builtin"));
    default:
      return false;
  }
}

type TokenEmitter = {
  src: string;
  out: ShellToken[];
  hasRun: boolean;
  runStart: number;
  runEnd: number;
  runRole: ShellRole | undefined;
};

function emit(emitter: TokenEmitter, start: number, end: number, role?: ShellRole): void {
  if (start >= end) return;
  if (emitter.hasRun && emitter.runRole === role && emitter.runEnd === start) {
    emitter.runEnd = end;
    return;
  }
  if (emitter.hasRun) {
    emitter.out.push(
      emitter.runRole
        ? { text: emitter.src.slice(emitter.runStart, emitter.runEnd), role: emitter.runRole }
        : { text: emitter.src.slice(emitter.runStart, emitter.runEnd) },
    );
  }
  emitter.runStart = start;
  emitter.runEnd = end;
  emitter.runRole = role;
  emitter.hasRun = true;
}

function flushEmitter(emitter: TokenEmitter): void {
  if (!emitter.hasRun) return;
  emitter.out.push(
    emitter.runRole
      ? { text: emitter.src.slice(emitter.runStart, emitter.runEnd), role: emitter.runRole }
      : { text: emitter.src.slice(emitter.runStart, emitter.runEnd) },
  );
  emitter.hasRun = false;
}

const SHELL_CACHE_LIMIT = 256;
const SHELL_CACHE_MAX_CHARS = 16_384;
export const SHELL_CACHE_MAX_TOTAL_CHARS = 512_000;
const shellTokenCache = new Map<string, ShellToken[]>();
let shellTokenCacheChars = 0;

registerHiddenCacheTrimmer(() => {
  const dropped = shellTokenCache.size;
  if (dropped === 0) return 0;
  shellTokenCache.clear();
  shellTokenCacheChars = 0;
  return dropped;
});

/** The command's tokens, adjacent ones of one role merged. */
export function shellTokens(command: string): ShellToken[] {
  const len = command.length;
  if (len === 0) return [];
  if (len <= SHELL_CACHE_MAX_CHARS) {
    const cached = shellTokenCache.get(command);
    if (cached !== undefined) {
      shellTokenCache.delete(command);
      shellTokenCache.set(command, cached);
      return cached;
    }
  }
  const limit = len < MAX_HIGHLIGHTED_COMMAND ? len : MAX_HIGHLIGHTED_COMMAND;
  const emitter: TokenEmitter = {
    src: command,
    out: [],
    hasRun: false,
    runStart: 0,
    runEnd: 0,
    runRole: undefined,
  };
  lexRange(command, 0, limit, emitter);
  if (limit < len) emit(emitter, limit, len);
  flushEmitter(emitter);
  const out = emitter.out;
  if (len <= SHELL_CACHE_MAX_CHARS) {
    if (!shellTokenCache.has(command)) shellTokenCacheChars += len;
    shellTokenCache.set(command, out);
    while (
      shellTokenCache.size > SHELL_CACHE_LIMIT ||
      (shellTokenCache.size > 1 && shellTokenCacheChars > SHELL_CACHE_MAX_TOTAL_CHARS)
    ) {
      const oldest = shellTokenCache.keys().next().value;
      if (oldest === undefined) break;
      shellTokenCache.delete(oldest);
      shellTokenCacheChars = Math.max(0, shellTokenCacheChars - oldest.length);
    }
  }
  return out;
}

/// The end of the quoted string that starts at `at` (its closing quote included), or `limit`.
function quoteEnd(src: string, at: number, limit: number): number {
  const quote = src.charCodeAt(at);
  if (quote === 39 /* ' */) {
    const close = src.indexOf("'", at + 1);
    return close < 0 || close >= limit ? limit : close + 1;
  }
  if (quote === 34 /* " */) {
    const close = src.indexOf('"', at + 1);
    const esc = src.indexOf("\\", at + 1);
    if (close >= 0 && close < limit && (esc < 0 || esc > close)) return close + 1;
    let i = esc >= 0 && esc < limit ? esc : at + 1;
    while (i < limit) {
      const c = src.charCodeAt(i);
      if (c === 34) return i + 1;
      i += c === 92 ? 2 : 1;
    }
    return limit;
  }
  let i = at + 1;
  while (i < limit && src.charCodeAt(i) !== quote) i += 1;
  return i + 1 < limit ? i + 1 : limit;
}

/// The end of the `$(…)`, `${…}` or backquote group that starts at `at`: past its matching close,
/// skipping quoted text, or `limit`.
function groupEnd(src: string, at: number, open: number, close: number, limit: number): number {
  let d = 0;
  for (let i = at; i < limit; i += 1) {
    const c = src.charCodeAt(i);
    if (c === 92 /* \ */) i += 1;
    else if ((c === 39 || c === 34) && open !== 96) i = quoteEnd(src, i, limit) - 1;
    else if (c === open && open !== close) d += 1;
    else if (c === close && (open === close ? i > at : (d -= 1) === 0)) return i + 1;
  }
  return limit;
}

/// How deep `$(…)` inside `$(…)` is highlighted as commands; deeper, one variable-colored run.
const MAX_DEPTH = 8;
let depth = 0;

/// Whether the `$` at `at` starts an expansion (else it is a plain `$`).
function startsExpansion(src: string, at: number, rangeLimit: number): boolean {
  if (at + 1 >= rangeLimit) return false;
  const next = src.charCodeAt(at + 1);
  return next < 128 && (SHELL_CHAR[next]! & SF_EXP_START) !== 0;
}

/// A `$` expansion at `at` (`$NAME`, `$1`, `$?`, `${…}`, `$(…)`, `$((…))`, `$'…'`), none of it past
/// `limit` (the end of the quote or word it is in): emits it and returns its end.
function expansion(src: string, at: number, limit: number, emitter: TokenEmitter): number {
  if (at + 1 >= limit) {
    emit(emitter, at, at + 1);
    return at + 1;
  }
  const next = src.charCodeAt(at + 1);
  if (next === 40 /* ( */) {
    // `$(…)`: its inner command is highlighted as a command; `$((…))` arithmetic (and a substitution
    // nested past MAX_DEPTH) reads as a variable.
    const end = groupEnd(src, at + 1, 40, 41, limit);
    if ((at + 2 < limit && src.charCodeAt(at + 2) === 40) || depth >= MAX_DEPTH) {
      emit(emitter, at, end, "variable");
      return end;
    }
    emit(emitter, at, at + 2, "variable");
    const closed = end > at + 2 && src.charCodeAt(end - 1) === 41;
    depth += 1;
    try {
      lexRange(src, at + 2, closed ? end - 1 : end, emitter);
    } finally {
      depth -= 1;
    }
    if (closed) emit(emitter, end - 1, end, "variable");
    return end;
  }
  if (next === 123 /* { */) {
    const end = groupEnd(src, at + 1, 123, 125, limit);
    emit(emitter, at, end, "variable");
    return end;
  }
  if (next === 39 /* ' */) {
    const end = quoteEnd(src, at + 1, limit);
    emit(emitter, at, end, "string");
    return end;
  }
  if (next < 128) {
    const flags = SHELL_CHAR[next]!;
    if ((flags & SF_VAR_START) !== 0) {
      const cap = at + 64 < limit ? at + 64 : limit;
      let j = at + 2;
      while (j < cap) {
        const d = src.charCodeAt(j);
        if (d < 128 && (SHELL_CHAR[d]! & SF_WORD) !== 0) j += 1;
        else break;
      }
      emit(emitter, at, j, "variable");
      return j;
    }
    if ((flags & SF_VAR_SPECIAL) !== 0) {
      emit(emitter, at, at + 2, "variable");
      return at + 2;
    }
  }
  // Cut at a quote's end: a plain `$`.
  emit(emitter, at, at + 1);
  return at + 1;
}

/// A double-quoted string at `at`: green, its `$` expansions in their own color.
function doubleQuoted(src: string, at: number, limit: number, rangeLimit: number, emitter: TokenEmitter): number {
  const end = quoteEnd(src, at, limit);
  const firstDollar = src.indexOf("$", at + 1);
  if (firstDollar < 0 || firstDollar >= end) {
    emit(emitter, at, end, "string");
    return end;
  }
  let from = at;
  for (let i = at + 1; i < end; i += 1) {
    const c = src.charCodeAt(i);
    if (c === 92 /* \ */) {
      i += 1;
      continue;
    }
    if (c !== 36 /* $ */ || !startsExpansion(src, i, rangeLimit)) continue;
    emit(emitter, from, i, "string");
    const after = expansion(src, i, end, emitter);
    from = after;
    i = after - 1;
  }
  emit(emitter, from, end, "string");
  return end;
}

/// Match `HEREDOC = /^(\d*)<<(-?)[ \t]*(['"]?)([A-Za-z_][\w.-]*)\3/` within `[i, opLimit)`.
function tryHeredoc(
  src: string,
  i: number,
  opLimit: number,
): { end: number; delimiter: string; strip: boolean } | undefined {
  let d = i;
  while (d < opLimit) {
    const ch = src.charCodeAt(d);
    if (ch >= 48 && ch <= 57) d += 1;
    else break;
  }
  if (d + 2 >= opLimit || src.charCodeAt(d) !== 60 || src.charCodeAt(d + 1) !== 60) return undefined;
  let k = d + 2;
  let strip = false;
  if (k < opLimit && src.charCodeAt(k) === 45 /* - */) {
    strip = true;
    k += 1;
  }
  while (k < opLimit) {
    const ws = src.charCodeAt(k);
    if (ws === 32 || ws === 9) k += 1;
    else break;
  }
  if (k >= opLimit) return undefined;
  let quote = 0;
  const qc = src.charCodeAt(k);
  if (qc === 39 || qc === 34) {
    quote = qc;
    k += 1;
  }
  if (k >= opLimit) return undefined;
  const first = src.charCodeAt(k);
  if (first >= 128 || (SHELL_CHAR[first]! & SF_VAR_START) === 0) return undefined;
  const delimStart = k;
  k += 1;
  while (k < opLimit) {
    const ch = src.charCodeAt(k);
    if (ch < 128 && (SHELL_CHAR[ch]! & SF_HEREDOC_DELIM) !== 0) k += 1;
    else break;
  }
  const delimEnd = k;
  if (quote !== 0) {
    if (k >= opLimit || src.charCodeAt(k) !== quote) return undefined;
    k += 1;
  }
  return { end: k, delimiter: src.slice(delimStart, delimEnd), strip };
}

/// Match `REDIRECT = /^(\d*)(&>>|&>|>>|>&|<&|>\||<>|>|<)(&?\d+-?|&-)?/` within `[i, opLimit)`.
/// Returns encoded `(end << 1) | (hasTargetAlready ? 1 : 0)`, or -1 if no match.
function tryRedirect(src: string, i: number, rangeStart: number, opLimit: number): number {
  let d = i;
  while (d < opLimit) {
    const ch = src.charCodeAt(d);
    if (ch >= 48 && ch <= 57) d += 1;
    else break;
  }
  if (d >= opLimit) return -1;
  // A digit only leads a redirection at a word's start (`2>&1`, not `a2>b`'s middle).
  if (d > i && i > rangeStart && !isWhitespace(src.charCodeAt(i - 1))) return -1;

  const op0 = src.charCodeAt(d);
  let k = -1;
  if (op0 === 62 /* > */) {
    const op1 = d + 1 < opLimit ? src.charCodeAt(d + 1) : -1;
    k = op1 === 62 || op1 === 38 || op1 === 124 ? d + 2 : d + 1;
  } else if (op0 === 60 /* < */) {
    const op1 = d + 1 < opLimit ? src.charCodeAt(d + 1) : -1;
    k = op1 === 38 || op1 === 62 ? d + 2 : d + 1;
  } else if (op0 === 38 /* & */) {
    if (d + 1 < opLimit && src.charCodeAt(d + 1) === 62) {
      k = d + 2 < opLimit && src.charCodeAt(d + 2) === 62 ? d + 3 : d + 2;
    }
  }
  if (k < 0) return -1;

  // Optional group 3: (&?\d+-?|&-)?
  let hasG3 = 0;
  if (k < opLimit) {
    const g0 = src.charCodeAt(k);
    if (g0 === 38 /* & */) {
      if (k + 1 < opLimit) {
        const g1 = src.charCodeAt(k + 1);
        if (g1 >= 48 && g1 <= 57) {
          k += 2;
          while (k < opLimit) {
            const ch = src.charCodeAt(k);
            if (ch >= 48 && ch <= 57) k += 1;
            else break;
          }
          if (k < opLimit && src.charCodeAt(k) === 45) k += 1;
          hasG3 = 1;
        } else if (g1 === 45 /* - */) {
          k += 2;
          hasG3 = 1;
        }
      }
    } else if (g0 >= 48 && g0 <= 57) {
      k += 1;
      while (k < opLimit) {
        const ch = src.charCodeAt(k);
        if (ch >= 48 && ch <= 57) k += 1;
        else break;
      }
      if (k < opLimit && src.charCodeAt(k) === 45) k += 1;
      hasG3 = 1;
    }
  }
  return (k << 1) | hasG3;
}

function isShellNumber(src: string, start: number, end: number): boolean {
  let p = start;
  while (p < end) {
    const c = src.charCodeAt(p);
    if (c >= 48 && c <= 57) p += 1;
    else break;
  }
  if (p === start) return false;
  if (p === end) return true;
  if (src.charCodeAt(p) !== 46 /* . */) return false;
  p += 1;
  if (p === end) return false;
  while (p < end) {
    const c = src.charCodeAt(p);
    if (c >= 48 && c <= 57) p += 1;
    else return false;
  }
  return true;
}

function flushWordPlain(
  emitter: TokenEmitter,
  plainFrom: number,
  to: number,
  role: ShellRole | undefined,
  eqPos: number,
): void {
  if (to <= plainFrom) return;
  if (eqPos >= 0 && role === "flag") {
    const cut = to < eqPos ? to : eqPos;
    if (cut > plainFrom) emit(emitter, plainFrom, cut, "flag");
    if (to > cut) emit(emitter, cut > plainFrom ? cut : plainFrom, to);
  } else {
    emit(emitter, plainFrom, to, role);
  }
}

function lexRange(src: string, rangeStart: number, limit: number, emitter: TokenEmitter): void {
  /// The next word starts a command.
  let commandAt = true;
  /// The next word follows a redirection: its target, not an argument.
  let target = false;
  /// Heredocs whose bodies start at the next line: their delimiter and whether `<<-` strips tabs.
  let pending: { delimiter: string; strip: boolean }[] | undefined;
  let i = rangeStart;
  while (i < limit) {
    const c = src.charCodeAt(i);
    if (c === 10 /* \n */) {
      emit(emitter, i, i + 1);
      i += 1;
      commandAt = true;
      // Heredoc bodies, each to its delimiter's own line: text, as a fenced block draws it.
      if (pending !== undefined && pending.length > 0) {
        const docs = pending;
        pending = undefined;
        for (let p = 0; p < docs.length; p += 1) {
          const doc = docs[p]!;
          const delim = doc.delimiter;
          const dLen = delim.length;
          let search = i;
          while (search < limit) {
            const hit = src.indexOf(delim, search);
            if (hit < 0 || hit + dLen > limit) {
              emit(emitter, i, limit, "string");
              i = limit;
              break;
            }
            const lineEnd = hit + dLen;
            let matched = lineEnd === limit || src.charCodeAt(lineEnd) === 10;
            let lineStart = hit;
            if (matched) {
              if (doc.strip) {
                while (lineStart > i && src.charCodeAt(lineStart - 1) === 9) lineStart -= 1;
              }
              matched = lineStart === i || src.charCodeAt(lineStart - 1) === 10;
            }
            if (matched) {
              emit(emitter, i, lineStart, "string");
              emit(emitter, lineStart, lineEnd, "operator");
              i = lineEnd;
              break;
            }
            const nextNl = src.indexOf("\n", hit);
            if (nextNl < 0 || nextNl >= limit) {
              emit(emitter, i, limit, "string");
              i = limit;
              break;
            }
            search = nextNl + 1;
          }
        }
      }
      continue;
    }
    // Any whitespace BREAK ends a word on (`\r` of a CRLF, `\f`, a no-break space) is stepped over
    // here, or `word` would return where it started and the loop would never end.
    if (isWhitespace(c) || (c === 92 /* \ */ && i + 1 < limit && src.charCodeAt(i + 1) === 10)) {
      const wsStart = i;
      i += c === 92 ? 2 : 1;
      while (i < limit) {
        const wc = src.charCodeAt(i);
        if (wc === 10) break;
        if (isWhitespace(wc)) i += 1;
        else if (wc === 92 && i + 1 < limit && src.charCodeAt(i + 1) === 10) i += 2;
        else break;
      }
      emit(emitter, wsStart, i);
      continue;
    }
    if (c === 35 /* # */) {
      const rawStop = src.indexOf("\n", i);
      const end = rawStop < 0 || rawStop >= limit ? limit : rawStop;
      emit(emitter, i, end, "comment");
      i = end;
      continue;
    }
    if (c === 60 /* < */ || c === 62 /* > */ || c === 38 /* & */ || (c >= 48 && c <= 57)) {
      const opLimit = i + 64 < limit ? i + 64 : limit;
      if (c === 60 || (c >= 48 && c <= 57)) {
        const hd = tryHeredoc(src, i, opLimit);
        if (hd !== undefined) {
          if (pending === undefined) pending = [];
          pending.push({ delimiter: hd.delimiter, strip: hd.strip });
          emit(emitter, i, hd.end, "operator");
          i = hd.end;
          continue;
        }
      }
      if (c === 60 && i + 2 < opLimit && src.charCodeAt(i + 1) === 60 && src.charCodeAt(i + 2) === 60) {
        emit(emitter, i, i + 3, "operator");
        i += 3;
        target = true;
        continue;
      }
      const redir = tryRedirect(src, i, rangeStart, opLimit);
      if (redir >= 0) {
        const rEnd = redir >>> 1;
        emit(emitter, i, rEnd, "operator");
        i = rEnd;
        // `>&2` and `2>&1` name their target already.
        target = (redir & 1) === 0;
        continue;
      }
    }
    // Control operators: && || ;; |& | ; & ( )
    if (c === 38 /* & */ || c === 124 /* | */ || c === 59 /* ; */ || c === 40 /* ( */ || c === 41 /* ) */) {
      let opLen = 1;
      if (i + 1 < limit) {
        const next = src.charCodeAt(i + 1);
        if (c === 38 && next === 38) opLen = 2;
        else if (c === 124 && (next === 124 || next === 38)) opLen = 2;
        else if (c === 59 && next === 59) opLen = 2;
      }
      emit(emitter, i, i + opLen, "operator");
      i += opLen;
      commandAt = c !== 41;
      target = false;
      continue;
    }

    // One word from `i`: scan once and track whether any inner quote/escape/expansion exists.
    const at = i;
    let end = at;
    let hasInner = false;
    while (end < limit) {
      const ch = src.charCodeAt(end);
      if (ch < 128) {
        const flags = SHELL_CHAR[ch]!;
        if ((flags & SF_BREAK) !== 0) break;
        if ((flags & SF_INNER) === 0) {
          end += 1;
          continue;
        }
        hasInner = true;
        if (ch === 92 /* \ */) end += 2;
        else if (ch === 39 || ch === 34) end = quoteEnd(src, end, limit);
        else if (ch === 36 /* $ */ && end + 1 < limit) {
          const next = src.charCodeAt(end + 1);
          if (next === 40) end = groupEnd(src, end + 1, 40, 41, limit);
          else if (next === 123) end = groupEnd(src, end + 1, 123, 125, limit);
          else end += 1;
        } else if (ch === 96 /* ` */) end = groupEnd(src, end, 96, 96, limit);
        else end += 1;
      } else {
        if (isUnicodeWhitespace(ch)) break;
        end += 1;
      }
    }
    if (end > limit) end = limit;

    const wordCommandAt = commandAt && !target;
    let keepsCommand = false;
    let role: ShellRole | undefined;
    let from = at;
    const wordLen = end - at;

    if (wordCommandAt && src.charCodeAt(at) === 45 /* - */) {
      role = "flag";
      keepsCommand = true;
    } else if (wordCommandAt) {
      // Check ASSIGN = /^[A-Za-z_]\w*(\[[^\]]*\])?\+?=/
      let assigned = false;
      const first = src.charCodeAt(at);
      if (first < 128 && (SHELL_CHAR[first]! & SF_VAR_START) !== 0) {
        let p = at + 1;
        while (p < end) {
          const ch = src.charCodeAt(p);
          if (ch < 128 && (SHELL_CHAR[ch]! & SF_WORD) !== 0) p += 1;
          else break;
        }
        const nameEnd = p;
        let ok = true;
        if (p < end && src.charCodeAt(p) === 91 /* [ */) {
          const closeBracket = src.indexOf("]", p + 1);
          if (closeBracket < 0 || closeBracket >= end) ok = false;
          else p = closeBracket + 1;
        }
        if (ok && p < end && src.charCodeAt(p) === 43 /* + */) p += 1;
        if (ok && p < end && src.charCodeAt(p) === 61 /* = */) {
          emit(emitter, at, nameEnd, "variable");
          emit(emitter, nameEnd, p + 1);
          from = p + 1;
          keepsCommand = true;
          assigned = true;
        }
      }
      if (!assigned) {
        const kw = wordLen <= 8 ? classifyKeyword(src, at, wordLen) : 0;
        if (kw !== 0) {
          emit(emitter, at, end, "keyword");
          i = end;
          if (target) target = false;
          else commandAt = commandAt && kw === 1;
          continue;
        }
        role = "command";
        keepsCommand = wordLen >= 3 && wordLen <= 7 && isPrefixCommand(src, at, wordLen);
      }
    } else {
      const c0 = src.charCodeAt(at);
      if (c0 === 45 /* - */) {
        if (wordLen === 2) {
          const c1 = src.charCodeAt(at + 1);
          if (c1 === 45 || !(c1 >= 48 && c1 <= 57)) role = "flag";
        } else if (wordLen > 2) {
          const c1 = src.charCodeAt(at + 1);
          if (c1 === 45) {
            const c2 = src.charCodeAt(at + 2);
            if (c2 !== 45 && !(c2 >= 48 && c2 <= 57)) role = "flag";
          } else if (!(c1 >= 48 && c1 <= 57)) {
            role = "flag";
          }
        }
      } else if (c0 >= 48 && c0 <= 57 && isShellNumber(src, at, end)) {
        role = "number";
      }
    }

    // A flag keeps its value plain (`--name=value`), and quoted or expanded parts their own colors.
    let eqPos = -1;
    if (role === "flag") {
      const found = src.indexOf("=", at);
      if (found >= 0 && found < end) eqPos = found;
    }

    if (!hasInner) {
      flushWordPlain(emitter, from, end, role, eqPos);
    } else {
      let plainFrom = from;
      for (let wi = from; wi < end;) {
        const wc = src.charCodeAt(wi);
        if (wc === 92 /* \ */) {
          wi = wi + 2 < end ? wi + 2 : end;
          continue;
        }
        if (wc === 39 /* ' */) {
          flushWordPlain(emitter, plainFrom, wi, role, eqPos);
          const stop = quoteEnd(src, wi, end);
          emit(emitter, wi, stop, "string");
          wi = plainFrom = stop;
          continue;
        }
        if (wc === 34 /* " */) {
          flushWordPlain(emitter, plainFrom, wi, role, eqPos);
          wi = plainFrom = doubleQuoted(src, wi, end, limit, emitter);
          continue;
        }
        if (wc === 96 /* ` */) {
          flushWordPlain(emitter, plainFrom, wi, role, eqPos);
          const stop = groupEnd(src, wi, 96, 96, end);
          emit(emitter, wi, stop, "variable");
          wi = plainFrom = stop;
          continue;
        }
        if (wc === 36 /* $ */ && startsExpansion(src, wi, limit)) {
          flushWordPlain(emitter, plainFrom, wi, role, eqPos);
          const after = expansion(src, wi, end, emitter);
          wi = plainFrom = after < end ? after : end;
          continue;
        }
        wi += 1;
      }
      flushWordPlain(emitter, plainFrom, end, role, eqPos);
    }

    i = end;
    if (target) target = false;
    else commandAt = commandAt && keepsCommand;
  }
}

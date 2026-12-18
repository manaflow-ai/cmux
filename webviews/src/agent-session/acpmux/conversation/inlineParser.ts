// Linear-time inline Markdown tokenizer and CommonMark-style emphasis delimiter resolver.
// Shared by the transcript renderer (inlineMarkdown.tsx), image scanner (markdownModel.ts),
// streaming tail closer (safeTail.ts), and question inline marks (question/inlineText.tsx).
//
// Using a delimiter stack instead of a single flat regex fixes nested emphasis (`**a *b* c:**`),
// triple-star emphasis (`***both***`, `**bold *italic***`, `***italic* bold**`), code spans and
// escapes containing `*`/`_`/`~` inside emphasis, and underscores inside italic (`_use snake_case_`),
// while keeping O(n) worst-case time via CommonMark's `openersBottom` table.

export type InlineNode =
  | { type: "text"; text: string }
  | { type: "code"; raw: string }
  | { type: "strong"; children: InlineNode[] }
  | { type: "em"; children: InlineNode[] }
  | { type: "del"; children: InlineNode[] }
  | { type: "image"; raw: string; alt: string; href: string }
  | { type: "link"; raw: string; label: string; href: string }
  | { type: "br" }
  | { type: "displayMath"; tex: string }
  | { type: "inlineMath"; tex: string }
  | { type: "escape"; char: string }
  | { type: "footnote"; id: string; raw: string };

type Mode = "full" | "simple";

type DelimChar = "*" | "_" | "~";

interface DelimToken {
  kind: "delim";
  char: DelimChar;
  count: number;
  origLen: number;
  canOpen: boolean;
  canClose: boolean;
  pos: number;
  before: string | undefined;
  after: string | undefined;
}

type Token = { kind: "node"; node: InlineNode } | DelimToken;

interface Item {
  token: Token;
  prev: Item | null;
  next: Item | null;
  /** Back-pointer when `token.kind === "delim"` is active in the delimiter list. */
  delim: DelimEntry | null;
}

interface DelimEntry {
  item: Item;
  token: DelimToken;
  prev: DelimEntry | null;
  next: DelimEntry | null;
}

const FULL_FAST_RE = /[`*_[\]!\\\n$~]/;
const SIMPLE_FAST_RE = /[`*_~[\\]/;

const WHITESPACE_RE = /\s/;
const PUNCTUATION_RE = /[\p{P}\p{S}]/u;
const ASCII_WORD_RE = /[A-Za-z0-9_]/;
const WORD_RE = /[\p{L}\p{N}_]/u;
const ESCAPABLE_RE = /^[\\`*_{}[\]()#+\-.!$|~<>]/;

// Exact same math patterns as markdownModel.ts:
// - `$$…$$` inside a paragraph (not prose words beside a space, so "echo $$ and $$" stays text)
// - `$…$` (Pandoc's rule: no space, `(` or `{` after opener; no space before or letter/digit after closer; no backtick inside)
const DISPLAY_MATH_RE = /\$\$(?!\s[A-Za-z\s'’,.;:!?"()-]*\$\$|[A-Za-z\s'’,.;:!?"()-]*\s\$\$)[^$\n]+?\$\$/y;
const INLINE_MATH_RE = /\$(?![({])(?=[^\s$])(?:\\.|[^$\\\n`])*?[^\s\\`$]\$(?![A-Za-z0-9])/y;
const FOOTNOTE_RE = /\[\^([\w-]+)\](?!:)/y;

function charBefore(source: string, index: number): string | undefined {
  if (index <= 0) return undefined;
  const code = source.charCodeAt(index - 1);
  if (code >= 0xdc00 && code <= 0xdfff && index >= 2) {
    const hi = source.charCodeAt(index - 2);
    if (hi >= 0xd800 && hi <= 0xdbff) return source.slice(index - 2, index);
  }
  return source[index - 1];
}

function charAfter(source: string, index: number): string | undefined {
  if (index >= source.length) return undefined;
  const code = source.charCodeAt(index);
  if (code >= 0xd800 && code <= 0xdbff && index + 1 < source.length) {
    const lo = source.charCodeAt(index + 1);
    if (lo >= 0xdc00 && lo <= 0xdfff) return source.slice(index, index + 2);
  }
  return source[index];
}

const isWhitespace = (ch: string | undefined): boolean => !ch || WHITESPACE_RE.test(ch);
const isPunctuation = (ch: string | undefined): boolean => Boolean(ch && PUNCTUATION_RE.test(ch));
const isAsciiWord = (ch: string | undefined): boolean => Boolean(ch && ASCII_WORD_RE.test(ch));
const isWord = (ch: string | undefined): boolean => Boolean(ch && WORD_RE.test(ch));

function isLeftFlanking(before: string | undefined, after: string | undefined): boolean {
  return !isWhitespace(after) && (!isPunctuation(after) || isWhitespace(before) || isPunctuation(before));
}

function isRightFlanking(before: string | undefined, after: string | undefined): boolean {
  return !isWhitespace(before) && (!isPunctuation(before) || isWhitespace(after) || isPunctuation(after));
}

/// Classifies a contiguous run of `*`, `_`, or `~` according to CommonMark flanking rules plus
/// cmux's code-prose safeguards:
/// - Single `*` never opens/closes against an ASCII word char (`2*3 and 4*5`, `a*b`) or `/` (`src/*.ts`, `https://h/*x*`).
/// - Single `_` never opens/closes intraword (`snake_case`, `café_bar_`) or against `/` (`src/_gen_/x.ts`, `/_next`).
/// - Multi-underscore runs (`__init__.py`, `__main__`) stay literal text.
/// - `~` only matches `~~` (GFM strikethrough).
function classifyDelimiter(
  char: DelimChar,
  len: number,
  before: string | undefined,
  after: string | undefined,
): { canOpen: boolean; canClose: boolean } {
  const left = isLeftFlanking(before, after);
  const right = isRightFlanking(before, after);
  if (char === "*") {
    if (len === 1) {
      return {
        canOpen: left && !isAsciiWord(before) && before !== "/" && before !== "\\",
        canClose: right && !isAsciiWord(after) && after !== "/",
      };
    }
    return { canOpen: left, canClose: right };
  }
  if (char === "_") {
    if (len !== 1) return { canOpen: false, canClose: false };
    return {
      canOpen: left && (!right || isPunctuation(before)) && !isWord(before) && before !== "/" && before !== "\\",
      canClose: right && (!left || isPunctuation(after)) && !isWord(after) && after !== "/",
    };
  }
  // `~`: GFM strikethrough (`~~`).
  if (len !== 2) return { canOpen: false, canClose: false };
  return { canOpen: left, canClose: right };
}

/// Scans a link/image destination `(url)` allowing one level of balanced parentheses and no spaces,
/// matching `(?:[^()\s]|\([^()\s]*\))+`. Returns the index of the closing `)`, or -1 if invalid.
function scanLinkDestination(source: string, openParen: number): number {
  let p = openParen + 1;
  while (p < source.length) {
    const ch = source[p]!;
    if (ch === ")") return p > openParen + 1 ? p : -1;
    if (WHITESPACE_RE.test(ch)) return -1;
    if (ch === "(") {
      p += 1;
      while (p < source.length && source[p] !== ")" && source[p] !== "(" && !WHITESPACE_RE.test(source[p]!)) {
        p += 1;
      }
      if (p >= source.length || source[p] !== ")") return -1;
      p += 1;
      continue;
    }
    p += 1;
  }
  return -1;
}

function tokenize(source: string, mode: Mode): Token[] {
  const tokens: Token[] = [];
  const full = mode === "full";
  let i = 0;
  let textStart = 0;

  // Monotonic guards so unmatched delimiters/brackets/dollars never cause O(n^2) rescans.
  let noMoreBacktick = false;
  let noMoreCloseBracket = false;
  let noLinkBefore = -1;
  let dollarLineEnd = -1;
  let lastDollarOnLine = -1;
  let noCloseParenBefore = -1;

  const flushText = (end: number) => {
    if (end > textStart) {
      tokens.push({ kind: "node", node: { type: "text", text: source.slice(textStart, end) } });
    }
  };

  while (i < source.length) {
    const ch = source[i]!;

    // Inline code span: `` `...` ``
    if (ch === "`") {
      if (!noMoreBacktick) {
        const close = source.indexOf("`", i + 1);
        if (close < 0) {
          noMoreBacktick = true;
        } else if (
          close > i + 1 &&
          (full || source.indexOf("\n", i + 1) === -1 || source.indexOf("\n", i + 1) > close)
        ) {
          flushText(i);
          tokens.push({ kind: "node", node: { type: "code", raw: source.slice(i + 1, close) } });
          i = close + 1;
          textStart = i;
          continue;
        }
      }
      i += 1;
      continue;
    }

    // Backslash: explicit `\(...\)` math (full mode) or backslash escape.
    if (ch === "\\") {
      if (full && source[i + 1] === "(" && i >= noCloseParenBefore) {
        const nl = source.indexOf("\n", i + 2);
        const lineEnd = nl < 0 ? source.length : nl;
        const close = source.indexOf("\\)", i + 2);
        if (close > i + 2 && close < lineEnd) {
          flushText(i);
          tokens.push({ kind: "node", node: { type: "inlineMath", tex: source.slice(i + 2, close).trim() } });
          i = close + 2;
          textStart = i;
          continue;
        }
        if (close < 0 || close >= lineEnd) noCloseParenBefore = lineEnd;
      }
      if (i + 1 < source.length && ESCAPABLE_RE.test(source[i + 1]!)) {
        flushText(i);
        tokens.push({ kind: "node", node: { type: "escape", char: source[i + 1]! } });
        i += 2;
        textStart = i;
        continue;
      }
      i += 1;
      continue;
    }

    // Line break (full mode)
    if (ch === "\n" && full) {
      flushText(i);
      tokens.push({ kind: "node", node: { type: "br" } });
      i += 1;
      textStart = i;
      continue;
    }

    // Math `$...$` / `$$...$$` (full mode)
    if (ch === "$" && full) {
      if (i >= dollarLineEnd) {
        const nl = source.indexOf("\n", i);
        dollarLineEnd = nl < 0 ? source.length : nl;
        lastDollarOnLine = source.lastIndexOf("$", dollarLineEnd - 1);
      }
      if (i < lastDollarOnLine) {
        if (source[i + 1] === "$") {
          DISPLAY_MATH_RE.lastIndex = i;
          const m = DISPLAY_MATH_RE.exec(source);
          if (m) {
            flushText(i);
            tokens.push({ kind: "node", node: { type: "displayMath", tex: m[0].slice(2, -2).trim() } });
            i += m[0].length;
            textStart = i;
            continue;
          }
        }
        if (i === 0 || (source[i - 1] !== "\\" && source[i - 1] !== "$")) {
          INLINE_MATH_RE.lastIndex = i;
          const m = INLINE_MATH_RE.exec(source);
          if (m) {
            flushText(i);
            tokens.push({ kind: "node", node: { type: "inlineMath", tex: m[0].slice(1, -1) } });
            i += m[0].length;
            textStart = i;
            continue;
          }
        }
      }
      i += 1;
      continue;
    }

    // Image `![alt](url)` (full mode)
    if (ch === "!" && full && source[i + 1] === "[" && !noMoreCloseBracket) {
      if (i + 1 >= noLinkBefore) {
        const close = source.indexOf("]", i + 2);
        if (close < 0) {
          noMoreCloseBracket = true;
        } else if (source[close + 1] === "(") {
          const end = scanLinkDestination(source, close + 1);
          if (end >= 0) {
            flushText(i);
            tokens.push({
              kind: "node",
              node: {
                type: "image",
                raw: source.slice(i, end + 1),
                alt: source.slice(i + 2, close),
                href: source.slice(close + 2, end),
              },
            });
            i = end + 1;
            textStart = i;
            continue;
          }
          noLinkBefore = close;
        } else {
          noLinkBefore = close;
        }
      }
      i += 1;
      continue;
    }

    // Link `[label](url)` or Footnote `[^id]`
    if (ch === "[") {
      if (!noMoreCloseBracket && i >= noLinkBefore) {
        const close = source.indexOf("]", i + 1);
        if (close < 0) {
          noMoreCloseBracket = true;
        } else {
          const label = source.slice(i + 1, close);
          const validLabel = full
            ? label.length > 0
            : label.length > 0 && !label.includes("[") && !label.includes("\n");
          if (validLabel && source[close + 1] === "(") {
            const end = scanLinkDestination(source, close + 1);
            if (end >= 0) {
              flushText(i);
              tokens.push({
                kind: "node",
                node: {
                  type: "link",
                  raw: source.slice(i, end + 1),
                  label,
                  href: source.slice(close + 2, end),
                },
              });
              i = end + 1;
              textStart = i;
              continue;
            }
            if (full) noLinkBefore = close;
          } else if (full) {
            noLinkBefore = close;
          } else if (source[close + 1] !== "(" && !label.includes("[")) {
            noLinkBefore = close;
          }
        }
      }
      if (full && source[i + 1] === "^" && !noMoreCloseBracket) {
        FOOTNOTE_RE.lastIndex = i;
        const m = FOOTNOTE_RE.exec(source);
        if (m) {
          flushText(i);
          tokens.push({ kind: "node", node: { type: "footnote", id: m[1]!, raw: m[0] } });
          i += m[0].length;
          textStart = i;
          continue;
        }
      }
      i += 1;
      continue;
    }

    // Emphasis / strikethrough delimiter runs: `*`, `_`, `~`
    if (ch === "*" || ch === "_" || ch === "~") {
      const start = i;
      while (i < source.length && source[i] === ch) i += 1;
      const len = i - start;
      const before = charBefore(source, start);
      const after = charAfter(source, i);
      const { canOpen, canClose } = classifyDelimiter(ch, len, before, after);
      if (canOpen || canClose) {
        flushText(start);
        tokens.push({
          kind: "delim",
          char: ch,
          count: len,
          origLen: len,
          canOpen,
          canClose,
          pos: start,
          before,
          after,
        });
        textStart = i;
      }
      continue;
    }

    i += 1;
  }

  flushText(source.length);
  return tokens;
}

/// Resolves emphasis and strikethrough delimiters in O(n) time using CommonMark §6.2's delimiter
/// stack algorithm with per-bucket `openersBottom` memoization.
function resolveDelimiters(tokens: Token[]): { head: Item | null; tail: Item | null; openDelims: DelimToken[] } {
  let head: Item | null = null;
  let tail: Item | null = null;
  let delimHead: DelimEntry | null = null;
  let delimTail: DelimEntry | null = null;

  for (const token of tokens) {
    const item: Item = { token, prev: tail, next: null, delim: null };
    if (tail) tail.next = item;
    else head = item;
    tail = item;

    if (token.kind === "delim") {
      const entry: DelimEntry = { item, token, prev: delimTail, next: null };
      item.delim = entry;
      if (delimTail) delimTail.next = entry;
      else delimHead = entry;
      delimTail = entry;
    }
  }

  const removeDelim = (entry: DelimEntry) => {
    if (entry.prev) entry.prev.next = entry.next;
    else delimHead = entry.next;
    if (entry.next) entry.next.prev = entry.prev;
    else delimTail = entry.prev;
    entry.item.delim = null;
  };

  const removeItem = (item: Item) => {
    if (item.prev) item.prev.next = item.next;
    else head = item.next;
    if (item.next) item.next.prev = item.prev;
    else tail = item.prev;
  };

  const openersBottom = new Map<string, DelimEntry | null>();
  let closer = delimHead;

  while (closer) {
    if (!closer.token.canClose || closer.token.count === 0) {
      closer = closer.next;
      continue;
    }

    const bucketKey = `${closer.token.char}:${closer.token.origLen % 3}:${closer.token.canOpen ? 1 : 0}`;
    const bottom = openersBottom.get(bucketKey) ?? null;

    let opener = closer.prev;
    let matched: DelimEntry | null = null;
    while (opener && opener !== bottom) {
      const ot = opener.token;
      const ct = closer.token;
      if (ot.canOpen && ot.char === ct.char && ot.count > 0) {
        // CommonMark §6.2 Rule of 3: if either can both open and close, the sum of original lengths
        // cannot be a multiple of 3 unless both lengths are multiples of 3.
        const oddMatch =
          ct.char !== "~" &&
          (ot.canClose || ct.canOpen) &&
          (ot.origLen + ct.origLen) % 3 === 0 &&
          (ot.origLen % 3 !== 0 || ct.origLen % 3 !== 0);
        if (!oddMatch) {
          matched = opener;
          break;
        }
      }
      opener = opener.prev;
    }

    if (!matched) {
      openersBottom.set(bucketKey, closer.prev);
      const next = closer.next;
      if (!closer.token.canOpen) removeDelim(closer);
      closer = next;
      continue;
    }

    const ot = matched.token;
    const ct = closer.token;
    const use = ct.char === "~" ? 2 : ot.count >= 2 && ct.count >= 2 ? 2 : 1;
    const tag: "strong" | "em" | "del" = ct.char === "~" ? "del" : use === 2 ? "strong" : "em";

    ot.count -= use;
    ct.count -= use;

    // Collect items strictly between `matched.item` and `closer.item`, turning any leftover
    // inner delimiters into literal text and removing them from the active delimiter list.
    const children: InlineNode[] = [];
    let cur = matched.item.next;
    while (cur && cur !== closer.item) {
      const nextItem = cur.next;
      if (cur.delim) removeDelim(cur.delim);
      if (cur.token.kind === "node") {
        appendNode(children, cur.token.node);
      } else if (cur.token.count > 0) {
        appendNode(children, { type: "text", text: cur.token.char.repeat(cur.token.count) });
      }
      cur = nextItem;
    }

    const wrappedItem: Item = {
      token: { kind: "node", node: { type: tag, children } },
      prev: matched.item,
      next: closer.item,
      delim: null,
    };
    matched.item.next = wrappedItem;
    closer.item.prev = wrappedItem;

    if (ot.count === 0) {
      removeDelim(matched);
      removeItem(matched.item);
    }

    if (ct.count === 0) {
      const next = closer.next;
      removeDelim(closer);
      removeItem(closer.item);
      closer = next;
    }
    // Otherwise `closer` still has remaining characters (e.g. `***` matched 1 and has 2 left):
    // stay on `closer` to match its remaining characters against earlier openers.
  }

  const openDelims: DelimToken[] = [];
  for (let d = delimHead; d; d = d.next) {
    if (d.token.canOpen && d.token.count > 0) openDelims.push(d.token);
  }
  return { head, tail, openDelims };
}

/// Appends `node` to `out`, coalescing adjacent `{ type: "text" }` nodes into one contiguous string
/// so downstream prose scanners (URLs, paths, GitHub refs, claims) see whole unbroken words.
function appendNode(out: InlineNode[], node: InlineNode): void {
  if (node.type === "text") {
    const prev = out.at(-1);
    if (prev?.type === "text") {
      prev.text += node.text;
      return;
    }
  }
  out.push(node);
}

function collectNodes(head: Item | null): InlineNode[] {
  const out: InlineNode[] = [];
  for (let cur = head; cur; cur = cur.next) {
    if (cur.token.kind === "node") {
      appendNode(out, cur.token.node);
    } else if (cur.token.count > 0) {
      appendNode(out, { type: "text", text: cur.token.char.repeat(cur.token.count) });
    }
  }
  return out;
}

/** Parses full transcript inline Markdown into a normalized AST with coalesced text nodes. */
export function parseInline(source: string): InlineNode[] {
  if (!source) return [];
  if (!FULL_FAST_RE.test(source)) return [{ type: "text", text: source }];
  const tokens = tokenize(source, "full");
  const { head } = resolveDelimiters(tokens);
  return collectNodes(head);
}

/** Parses single-line question inline Markdown (code, bold, italic, struck, link label, escape). */
export function parseSimpleInline(source: string): InlineNode[] {
  if (!source) return [];
  if (!SIMPLE_FAST_RE.test(source)) return [{ type: "text", text: source }];
  const tokens = tokenize(source, "simple");
  const { head } = resolveDelimiters(tokens);
  return collectNodes(head);
}

/// Returns whether a single-character `*` or `_` opener is conservative enough to auto-close while
/// streaming (safeTail.ts): only after line-start, whitespace, `(`, `[`, quotes, or `*`, and not
/// a glob like `*.ts`.
const SAFE_ITALIC_BEFORE = /^[\s(["'*]$/;

/// Closes any unclosed bold (`**`/`***`) or single-line italic (`*`/`_`) runs in `paragraph`
/// (the streaming tail's last paragraph) in LIFO order, placing the synthetic closer before
/// trailing whitespace so CommonMark right-flanking rules always match while streaming.
export function closeStreamingEmphasis(text: string, paragraphStart: number, ruleLineRe: RegExp): string {
  // 1. Hold trailing unattached `*` runs preceded by whitespace (e.g. `foo *`, `foo **`, `**foo *`),
  //    which cannot close anything yet and are waiting for the character after them.
  let out = text.replace(/(?<=^|[\s(\[])\*{1,3}$/, "").replace(/(?<=^|[\s(\[])_$/, "");

  const rawParagraph = out.slice(paragraphStart).replace(ruleLineRe, "");
  const tokens = tokenize(rawParagraph, "full");
  const { tail, openDelims } = resolveDelimiters(tokens);

  // 2. If there are no open `*`/`_` delimiters at all, hold back a lone trailing `*` or `_`
  //    ONLY when it was not consumed as the closer of a matched emphasis span (e.g. `2*`,
  //    `foo_`, `src/*`, `foo (*` are held; `*italic*` and `_really_` stay intact).
  const hasOpenStarOrUnder = openDelims.some((d) => d.char === "*" || d.char === "_");
  if (!hasOpenStarOrUnder) {
    const trailingConsumed =
      tail?.token.kind === "node" && (tail.token.node.type === "em" || tail.token.node.type === "strong");
    return trailingConsumed ? out : out.replace(/(?<![*_\\])[*_]$/, "");
  }

  // 3. Collect closing markers in LIFO order (innermost open delimiter closes first).
  //    - Multi-star openers (`origLen >= 2`) auto-close anywhere in the paragraph.
  //    - Single `*` / `_` openers auto-close only on the last line and only after a safe lead-in.
  const lastLineStart = rawParagraph.lastIndexOf("\n") + 1;
  let closing = "";
  for (let idx = openDelims.length - 1; idx >= 0; idx -= 1) {
    const d = openDelims[idx]!;
    if (d.char === "~") continue;
    if (d.char === "*" && d.origLen >= 2) {
      closing += "*".repeat(d.count);
      continue;
    }
    if (d.pos < lastLineStart) continue;
    if (d.before !== undefined && !SAFE_ITALIC_BEFORE.test(d.before)) continue;
    if (d.char === "*" && d.after === ".") continue;
    closing += d.char.repeat(d.count);
  }

  if (!closing) return out;

  // Place the synthetic closing markers before any trailing spaces/tabs so CommonMark
  // right-flanking (`!isWhitespace(before)`) stays true while typing words inside bold/italic.
  const trailingWs = /\s+$/.exec(out)?.[0] ?? "";
  if (trailingWs) {
    return out.slice(0, out.length - trailingWs.length) + closing + trailingWs;
  }
  return out + closing;
}

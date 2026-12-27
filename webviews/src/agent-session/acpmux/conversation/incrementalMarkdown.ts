// Incremental parsing of a streaming agent message. A delta only appends text, so every block
// before the last safe boundary is final: it is parsed once, keeps its object (so a memoized block
// never renders again) and its key. Only the tail after that boundary is parsed again.
import { type MdBlock, parseMarkdown } from "./markdownModel";
import { fenceStep } from "./fenceRule";
import { safeTail } from "./safeTail";
import { turnRenderCache } from "./turnRenderCache";

export type KeyedBlock = { key: string; block: MdBlock };

/// A finished message's parse, by its text: a row that mounts again (scrolled back into view, a
/// fling passing over it, a chat reopened) reads the blocks it drew last time instead of parsing
/// its whole text again on the frame that shows it. Least recently used out past the caps (entries,
/// and characters of text held, so a few huge replies cannot pin megabytes).
type WholeParse = {
  closed: readonly KeyedBlock[];
  closedEnd: number;
  tail: KeyedBlock[];
  closedFences: number;
  fenceOpen: boolean;
};
const WHOLE_PARSES_CAP = 2048;
const WHOLE_PARSES_CHARS = 2_000_000;
const wholeParses = new Map<string, WholeParse>();
let wholeChars = 0;
const wholeKey = (source: string, messageAt: number | undefined) => `${messageAt ?? ""}\u0000${source}`;

export const HIDDEN_WHOLE_PARSES_CAP = 32;
export const HIDDEN_WHOLE_PARSES_CHARS = 128_000;

/// Trims older finished-message Markdown ASTs when a page goes hidden while keeping the newest replies warm.
export function trimWholeParsesForHidden(
  maxEntries = HIDDEN_WHOLE_PARSES_CAP,
  maxChars = HIDDEN_WHOLE_PARSES_CHARS,
): number {
  let evicted = 0;
  while (wholeParses.size > maxEntries || (wholeChars > maxChars && wholeParses.size > 0)) {
    const oldest = wholeParses.keys().next().value;
    if (oldest === undefined) break;
    wholeParses.delete(oldest);
    wholeChars = Math.max(0, wholeChars - oldest.length);
    evicted += 1;
  }
  return evicted;
}

/// Tests: clear the in-memory finished-message parse cache to simulate a fresh page/relaunch.
export function clearWholeParsesForTest(): void {
  wholeParses.clear();
  wholeChars = 0;
}

const LIST_START = /^(\s*)([-*+]|\d+[.)])\s+/;
const DISPLAY_OPEN = /^\s*\\\[/;
const DISPLAY_CLOSE = /\\\]\s*$/;
/// A line opening a `$$` display that does not close on it (Markdown.tsx displayMath).
const DOLLARS_OPEN = /^\s*\$\$(?!.*\$\$)/;
const DOLLARS_CLOSE = /\$\$/;

/**
 * Parses a growing Markdown text the way `parseMarkdown` parses it whole. A boundary is the start
 * of a complete line that follows a blank line, outside a code fence and an open `\[` or `$$` display, and
 * starts a block on its own (no indent, no list marker that would continue the list above). The
 * parser never joins blocks across such a line, so the text before it parses the same alone.
 * A block's key is its index in the message: blocks only ever append, and the blocks before a
 * boundary never change, so a block keeps its key from the first frame it shows to its last.
 */
export class IncrementalMarkdown {
  private source = "";
  private streaming = false;
  private messageAt?: number;
  /// Replaced, never changed in place, when blocks close: the same array until the next one does,
  /// so a caller can keep what it drew from it (Markdown's closed blocks).
  private closed: readonly KeyedBlock[] = [];
  private closedEnd = 0;
  private closedPrefix = "";
  private tail: KeyedBlock[] = [];
  /// Counts the times the closed blocks were dropped or replaced by another text's: within one
  /// generation the closed text only grows, so a scan of it (replyScan.ts) only adds to what it read.
  private generation = 0;
  /// The fence lines before `closedEnd`, counted as `fenceLines` counts them. It can be odd: a
  /// fence line inside a `$$` display counts here but does not open a fence for the boundary.
  private closedFences = 0;
  /// The source has an odd number of fence lines: its last block is a fence still arriving.
  fenceOpen = false;
  /// The characters the last update parsed (for tests and the debug perf report).
  lastParsedLength = 0;
  /// When the streaming tail ends in an open code fence, tracks its opener so pure appends inside
  /// the fence update in O(delta) without rescanning the entire fence from `closedEnd`.
  private openFence:
    | {
        readonly fenceChar: string;
        readonly fenceLen: number;
        readonly bodyStart: number;
        readonly blockIndex: number;
      }
    | undefined;

  /// How many of the blocks the last update returned are closed: they lie before the last safe
  /// boundary, keep their objects and never parse again. The rest (the tail) is the open part.
  get closedCount(): number {
    return this.closed.length;
  }

  /// `streaming`: the tail draws only what is safe to draw half-written (safeTail.ts).
  update(source: string, options: { streaming?: boolean; messageAt?: number } = {}): KeyedBlock[] {
    this.advance(source, options);
    return [...this.closed, ...this.tail];
  }

  /// The blocks before the last boundary, which never change again in this generation.
  get closedBlocks(): readonly KeyedBlock[] {
    return this.closed;
  }

  /// The blocks after it, parsed again on every update.
  get tailBlocks(): readonly KeyedBlock[] {
    return this.tail;
  }

  /// Where the closed blocks' text ends in the source, and the generation they belong to.
  get closedState(): { end: number; generation: number } {
    return { end: this.closedEnd, generation: this.generation };
  }

  /// `update` without joining the blocks into one list (Markdown reads them closed and tail apart).
  advance(source: string, options: { streaming?: boolean; messageAt?: number } = {}): void {
    const streaming = options.streaming ?? false;
    const messageAt = options.messageAt;
    if (source === this.source && streaming === this.streaming && messageAt === this.messageAt) return;
    // A parser that has drawn nothing yet, given a finished text it parsed before: the same blocks.
    const fresh = this.source === "" && this.closedEnd === 0 && !streaming && source !== "";
    if (fresh) {
      const key = wholeKey(source, messageAt);
      const known = wholeParses.get(key) ?? turnRenderCache.getMarkdownParse(source, messageAt);
      if (known) {
        if (wholeParses.has(key)) wholeParses.delete(key);
        else wholeChars += key.length;
        wholeParses.set(key, known);
        this.streaming = false;
        this.messageAt = messageAt;
        this.source = source;
        this.lastParsedLength = 0;
        this.generation += 1;
        this.closed = known.closed;
        this.closedEnd = known.closedEnd;
        this.closedPrefix = known.closedEnd > 0 ? source.slice(0, known.closedEnd) : "";
        this.tail = known.tail;
        this.closedFences = known.closedFences;
        this.fenceOpen = known.fenceOpen;
        return;
      }
    }
    const prevSource = this.source;
    const wasStreaming = this.streaming;
    this.streaming = streaming;
    if (messageAt !== this.messageAt || (this.closedEnd > 0 && !source.startsWith(this.closedPrefix))) this.reset();
    this.messageAt = messageAt;
    // Fast path: growing an open streaming code fence appends only inside the fence body.
    // Scan only the lines touched by the new delta; fall through to full parse whenever a line
    // could close the fence or look like an incomplete closing fence (`safeTail`).
    if (
      streaming &&
      wasStreaming &&
      this.openFence !== undefined &&
      prevSource.length > 0 &&
      source.length > prevSource.length &&
      source.startsWith(prevSource)
    ) {
      const { fenceChar, fenceLen, bodyStart, blockIndex } = this.openFence;
      const tailEntry = this.tail[blockIndex];
      if (tailEntry?.block.type === "code" && tailEntry.block.open === true) {
        const lineStart = Math.max(bodyStart, prevSource.lastIndexOf("\n") + 1);
        if (!completedLineClosesFence(source, lineStart, fenceChar, fenceLen)) {
          const deltaLen = source.length - prevSource.length;
          this.source = source;
          this.lastParsedLength = deltaLen;
          // Mirror safeTail's exact open-fence holding rule for the trailing incomplete line.
          const lastNl = source.lastIndexOf("\n");
          const trailingLine = lastNl >= bodyStart ? source.slice(lastNl + 1) : source.slice(bodyStart);
          const holdTrailing = isHeldOpenFenceLine(trailingLine, fenceChar, fenceLen);
          const nextCode = holdTrailing
            ? lastNl > bodyStart
              ? source.slice(bodyStart, lastNl)
              : ""
            : source.slice(bodyStart);
          if (nextCode === tailEntry.block.code) return;
          const nextEntry: KeyedBlock = {
            key: tailEntry.key,
            block: { ...tailEntry.block, code: nextCode },
          };
          const nextTail = this.tail.slice();
          nextTail[blockIndex] = nextEntry;
          this.tail = nextTail;
          return;
        }
      }
    }
    this.openFence = undefined;
    this.source = source;
    this.lastParsedLength = 0;
    const boundary = lastBlockBoundary(source, this.closedEnd);
    if (boundary > this.closedEnd) {
      const closing = source.slice(this.closedEnd, boundary);
      this.closed = [...this.closed, ...this.parse(closing, this.closed.length)];
      this.closedFences += fenceLines(closing);
      this.closedEnd = boundary;
      this.closedPrefix = source.slice(0, boundary);
    }
    const rest = source.slice(this.closedEnd);
    // A boundary starts a line with a non-space character, so no fence line spans it and the
    // count of the whole source is the closed count plus the tail's.
    this.fenceOpen = (this.closedFences + fenceLines(rest)) % 2 === 1;
    // `parse` already keeps each tail block's object when it draws the same.
    const parsedRest = streaming ? safeTail(rest) : rest;
    this.tail = this.parse(parsedRest, this.closed.length);
    if (streaming && this.fenceOpen && this.tail.length > 0) {
      const lastIdx = this.tail.length - 1;
      const lastBlock = this.tail[lastIdx]!.block;
      if (lastBlock.type === "code" && lastBlock.open === true) {
        this.openFence = detectOpenFenceTail(source, this.closedEnd, parsedRest, lastBlock.code, lastIdx);
      }
    }
    if (fresh) {
      const key = wholeKey(source, messageAt);
      const parsed: WholeParse = {
        closed: this.closed,
        closedEnd: this.closedEnd,
        tail: this.tail,
        closedFences: this.closedFences,
        fenceOpen: this.fenceOpen,
      };
      wholeParses.set(key, parsed);
      turnRenderCache.putMarkdownParse(source, messageAt, parsed);
      wholeChars += key.length;
      while (wholeParses.size > WHOLE_PARSES_CAP || (wholeChars > WHOLE_PARSES_CHARS && wholeParses.size > 1)) {
        const oldest = wholeParses.keys().next().value!;
        wholeParses.delete(oldest);
        wholeChars -= oldest.length;
      }
    }
  }

  private reset(): void {
    this.generation += 1;
    this.source = "";
    this.messageAt = undefined;
    this.closed = [];
    this.closedEnd = 0;
    this.closedPrefix = "";
    this.tail = [];
    this.closedFences = 0;
    this.openFence = undefined;
  }

  private parse(text: string, first: number): KeyedBlock[] {
    this.lastParsedLength += text.length;
    return parseMarkdown(text, { messageAt: this.messageAt }).map((block, index) => {
      const key = String(first + index);
      // A tail block that closes now keeps the object it had, so it does not render again.
      const atIndex = this.tail[index];
      const open = atIndex?.key === key ? atIndex : this.tail.find((entry) => entry.key === key);
      if (open) {
        if (sameBlock(open.block, block)) return open;
        return { key, block: stabilizeTailBlock(open.block, block) };
      }
      return { key, block };
    });
  }
}

/// The last block boundary of `source` after `from` (itself a boundary, or 0), or `from` when
/// there is none: the start of a complete line after a blank line, outside a code fence and an
/// open `\[` or `$$` display, that starts a block on its own. Text before it parses the same alone, in
/// this renderer and in the estimator's lexer.
export function lastBlockBoundary(source: string, from: number): number {
  let boundary = from;
  let fenced = 0;
  let display = false;
  let closer = DISPLAY_CLOSE;
  // The closed end always follows a blank line.
  let previousBlank = true;
  let start = from;
  while (start < source.length) {
    const newline = source.indexOf("\n", start);
    if (newline < 0) break; // The last line is still streaming.
    const line = source.slice(start, newline).replace(/\r$/, "");
    if (start > from && previousBlank && fenced === 0 && !display && /^\S/.test(line) && !LIST_START.test(line))
      boundary = start;
    if (!display && fenceStep(fenced, line) !== fenced) fenced = fenceStep(fenced, line);
    else if (fenced === 0) {
      if (display) display = !closer.test(line);
      else if (DOLLARS_OPEN.test(line)) [display, closer] = [true, DOLLARS_CLOSE];
      else if (DISPLAY_OPEN.test(line))
        [display, closer] = [!DISPLAY_CLOSE.test(line.replace(DISPLAY_OPEN, "")), DISPLAY_CLOSE];
    }
    previousBlank = !line.trim();
    start = newline + 1;
  }
  return boundary;
}

const FENCE_LINES = /^\s*```/gm;
/// The fence lines of `text`, counted the way Markdown counts them for an open fence.
export function fenceLines(text: string): number {
  return text.match(FENCE_LINES)?.length ?? 0;
}

function sameBlocks(a: readonly MdBlock[], b: readonly MdBlock[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (!sameBlock(a[i]!, b[i]!)) return false;
  }
  return true;
}

function sameStringArray(a: readonly (string | null)[], b: readonly (string | null)[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/// Whether two parsed blocks draw the same without JSON serialization allocations.
function sameBlock(a: MdBlock, b: MdBlock): boolean {
  if (a === b) return true;
  if (a.type !== b.type) return false;
  switch (a.type) {
    case "heading":
      return b.type === "heading" && a.level === b.level && a.text === b.text;
    case "paragraph":
      return b.type === "paragraph" && a.text === b.text;
    case "hr":
      return true;
    case "blockquote":
      return b.type === "blockquote" && sameBlocks(a.children, b.children);
    case "list": {
      if (b.type !== "list" || a.ordered !== b.ordered || a.start !== b.start || a.items.length !== b.items.length) {
        return false;
      }
      for (let i = 0; i < a.items.length; i += 1) {
        const ai = a.items[i]!;
        const bi = b.items[i]!;
        if (
          ai.text !== bi.text ||
          ai.task !== bi.task ||
          ai.checked !== bi.checked ||
          !sameBlocks(ai.children, bi.children)
        ) {
          return false;
        }
      }
      return true;
    }
    case "table": {
      if (
        b.type !== "table" ||
        a.rows.length !== b.rows.length ||
        !sameStringArray(a.align, b.align) ||
        !sameStringArray(a.header, b.header)
      ) {
        return false;
      }
      for (let i = 0; i < a.rows.length; i += 1) {
        if (!sameStringArray(a.rows[i]!, b.rows[i]!)) return false;
      }
      return true;
    }
    case "code":
      return b.type === "code" && a.lang === b.lang && a.open === b.open && a.code === b.code;
    case "math":
      return b.type === "math" && a.tex === b.tex;
    case "footnote":
      return b.type === "footnote" && a.id === b.id && a.text === b.text;
  }
}

/// Whether any completed line (ending in `\n`) starting at or after `from` closes an open code fence.
function completedLineClosesFence(source: string, from: number, fenceChar: string, fenceLen: number): boolean {
  let start = from;
  while (start < source.length) {
    const nl = source.indexOf("\n", start);
    if (nl < 0) break;
    let i = start;
    let spaces = 0;
    while (i < nl && source[i] === " " && spaces < 3) {
      i += 1;
      spaces += 1;
    }
    if (i < nl && source[i] === fenceChar) {
      let count = 0;
      while (i + count < nl && source[i + count] === fenceChar) count += 1;
      let rest = i + count;
      while (rest < nl && (source[rest] === " " || source[rest] === "\t" || source[rest] === "\r")) rest += 1;
      if (rest === nl && count >= fenceLen) return true;
    }
    start = nl + 1;
  }
  return false;
}

/// Exact mirror of `safeTail.ts`'s open-fence trailing-line hold (`^\s*(?:`{1,fence}[^`]*)?$`).
function isHeldOpenFenceLine(line: string, fenceChar: string, fenceLen: number): boolean {
  let i = 0;
  while (i < line.length && (line[i] === " " || line[i] === "\t" || line[i] === "\r")) i += 1;
  if (i === line.length) return true;
  if (fenceChar !== "`" || line[i] !== "`") return false;
  let count = 0;
  while (i + count < line.length && line[i + count] === "`") count += 1;
  if (count > fenceLen) return false;
  return line.indexOf("`", i + count) < 0;
}

/// Locates the opener of an open streaming code fence at the end of `source` (starting at `from`)
/// so subsequent appends inside the fence body can update in O(delta).
function detectOpenFenceTail(
  source: string,
  from: number,
  parsedRest: string,
  parsedCode: string,
  blockIndex: number,
): { fenceChar: string; fenceLen: number; bodyStart: number; blockIndex: number } | undefined {
  // Verify `parsedRest` is a prefix of `source.slice(from)` (true whenever `safeTail` only held
  // the trailing incomplete line inside an open fence).
  if (!source.startsWith(parsedRest, from)) return undefined;
  let bodyStart: number;
  if (parsedCode.length > 0) {
    bodyStart = from + parsedRest.length - parsedCode.length;
    if (bodyStart <= from || source.slice(bodyStart, bodyStart + parsedCode.length) !== parsedCode) return undefined;
    if (source[bodyStart - 1] !== "\n") return undefined;
  } else {
    // Fence just opened (` ```lang\n`), so `parsedRest` ends on the opener line and body starts after its `\n`.
    const afterOpener = from + parsedRest.length;
    if (source[afterOpener] === "\n") bodyStart = afterOpener + 1;
    else if (afterOpener > from && source[afterOpener - 1] === "\n") bodyStart = afterOpener;
    else return undefined;
  }
  const openerStart = Math.max(from, source.lastIndexOf("\n", bodyStart - 2) + 1);
  const openerLine = source.slice(openerStart, bodyStart - 1).replace(/\r$/, "");
  const match = /^ {0,3}(`{3,}|~{3,})/.exec(openerLine);
  if (!match) return undefined;
  const fence = match[1]!;
  return { fenceChar: fence[0]!, fenceLen: fence.length, bodyStart, blockIndex };
}

function sameListItem(
  a: Extract<MdBlock, { type: "list" }>["items"][number],
  b: Extract<MdBlock, { type: "list" }>["items"][number],
): boolean {
  return (
    a === b || (a.text === b.text && a.task === b.task && a.checked === b.checked && sameBlocks(a.children, b.children))
  );
}

/// Reuses unchanged item/row object references inside a growing streaming `list` or `table` so
/// memoized row/item components skip re-rendering every finished entry on each token.
function stabilizeTailBlock(prev: MdBlock, next: MdBlock): MdBlock {
  if (prev.type === "list" && next.type === "list" && prev.ordered === next.ordered && prev.start === next.start) {
    let reused = false;
    const items = next.items.map((item, i) => {
      const prior = i < prev.items.length ? prev.items[i] : undefined;
      if (prior && sameListItem(prior, item)) {
        reused = true;
        return prior;
      }
      return item;
    });
    return reused ? { ...next, items } : next;
  }
  if (prev.type === "table" && next.type === "table") {
    const align = sameStringArray(prev.align, next.align) ? prev.align : next.align;
    const header = sameStringArray(prev.header, next.header) ? prev.header : next.header;
    let reusedRow = false;
    const rows = next.rows.map((row, i) => {
      const prior = i < prev.rows.length ? prev.rows[i] : undefined;
      if (prior && sameStringArray(prior, row)) {
        reusedRow = true;
        return prior;
      }
      return row;
    });
    if (align !== next.align || header !== next.header || reusedRow) {
      return { ...next, align, header, rows };
    }
  }
  return next;
}

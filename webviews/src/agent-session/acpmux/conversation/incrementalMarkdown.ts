// Incremental parsing of a streaming agent message. A delta only appends text, so every block
// before the last safe boundary is final: it is parsed once, keeps its object (so a memoized block
// never renders again) and its key. Only the tail after that boundary is parsed again.
import { type MdBlock, parseMarkdown } from "./markdownModel";
import { fenceStepSpan, isJsWhitespace } from "./fenceRule";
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

function isBlankLineSpan(source: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = source.charCodeAt(i);
    if (c > 32 && c < 160) return false;
    if (!isJsWhitespace(c)) return false;
  }
  return true;
}

/// Zero-alloc check for `LIST_START = /^(\s*)([-*+]|\d+[.)])\s+/` when the caller already verified
/// `source[start]` is non-whitespace (so `\s*` is empty).
function isUnindentedListStartSpan(source: string, start: number, end: number): boolean {
  if (start >= end) return false;
  const c = source.charCodeAt(start);
  if (c === 45 || c === 42 || c === 43) {
    return start + 1 < end && isJsWhitespace(source.charCodeAt(start + 1));
  }
  if (c >= 48 && c <= 57) {
    let i = start + 1;
    while (i < end && source.charCodeAt(i) >= 48 && source.charCodeAt(i) <= 57) i += 1;
    if (i + 1 < end) {
      const p = source.charCodeAt(i);
      if (p === 46 || p === 41) return isJsWhitespace(source.charCodeAt(i + 1));
    }
  }
  return false;
}

function endsWithDisplayBracketCloseSpan(source: string, start: number, end: number): boolean {
  let i = end;
  while (i > start && isJsWhitespace(source.charCodeAt(i - 1))) i -= 1;
  return i - 2 >= start && source.charCodeAt(i - 2) === 92 && source.charCodeAt(i - 1) === 93;
}

/// Whether `source[start..end)` starts with optional whitespace followed by ```` ``` ````.
function isFenceLineSpan(source: string, start: number, end: number): boolean {
  if (start + 2 >= end) return false;
  const c0 = source.charCodeAt(start);
  if (c0 > 32 && c0 < 160 && c0 !== 96) return false;
  let i = start;
  while (i < end && isJsWhitespace(source.charCodeAt(i))) i += 1;
  return (
    i + 2 < end && source.charCodeAt(i) === 96 && source.charCodeAt(i + 1) === 96 && source.charCodeAt(i + 2) === 96
  );
}

/// Counts `/^\s*```/gm` matches inside `source[from..to)` without regex or array allocation.
function fenceLinesSpan(source: string, from: number, to: number): number {
  let pos = source.indexOf("```", from);
  if (pos < 0 || pos >= to) return 0;
  let count = 0;
  const hasLineBreaks = source.indexOf("\r", from) >= 0;
  while (pos >= 0 && pos < to) {
    let allWs = true;
    for (let k = pos - 1; k >= from; k -= 1) {
      const c = source.charCodeAt(k);
      if (c === 10 || c === 13 || c === 0x2028 || c === 0x2029) break;
      if (!isJsWhitespace(c)) {
        allWs = false;
        break;
      }
    }
    if (allWs) count += 1;
    if (!hasLineBreaks) {
      const nl = source.indexOf("\n", pos + 3);
      if (nl < 0 || nl >= to) break;
      pos = source.indexOf("```", nl + 1);
    } else {
      pos = source.indexOf("```", pos + 3);
    }
  }
  return count;
}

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
  /// Incremental line-scanner cursor over completed lines in `[this.closedEnd, this.scanPos)`.
  /// Pure appends advance only newly completed lines in O(delta), avoiding O(N^2) tail rescans.
  private scanPos = 0;
  private scanFenced = 0;
  private scanDisplay: 0 | 1 | 2 = 0;
  private scanPrevBlank = true;
  private scanBoundary = 0;
  private scanTailFences = 0;
  /// Memoized `parsedRest` from the previous update so held streaming tails (e.g. a table row,
  /// link, or math span still being typed) skip redundant `parseMarkdown` calls completely.
  private lastTailSource: string | undefined = undefined;
  private lastTailClosedEnd = -1;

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

  private resetScanCursor(from: number): void {
    this.scanPos = from;
    this.scanFenced = 0;
    this.scanDisplay = 0;
    this.scanPrevBlank = true;
    this.scanBoundary = from;
    this.scanTailFences = 0;
  }

  /// Advances the incremental line-scanner cursor over newly completed lines (ending in `\n`).
  private advanceScanCursor(source: string): void {
    const from = this.closedEnd;
    let start = this.scanPos;
    let fenced = this.scanFenced;
    let display = this.scanDisplay;
    let previousBlank = this.scanPrevBlank;
    let boundary = this.scanBoundary;
    let tailFences = this.scanTailFences;
    const len = source.length;
    while (start < len) {
      const newline = source.indexOf("\n", start);
      if (newline < 0) break; // The last line is still streaming.
      const lineEnd = newline > start && source.charCodeAt(newline - 1) === 13 ? newline - 1 : newline;
      if (start === lineEnd) {
        previousBlank = true;
        start = newline + 1;
        continue;
      }
      const c0 = source.charCodeAt(start);
      const plainFirst = c0 > 32 && c0 < 160;
      if (!plainFirst || c0 === 96) {
        if (isFenceLineSpan(source, start, lineEnd)) tailFences += 1;
      }
      if (
        start > from &&
        previousBlank &&
        fenced === 0 &&
        display === 0 &&
        (plainFirst || !isJsWhitespace(c0)) &&
        !isUnindentedListStartSpan(source, start, lineEnd)
      ) {
        boundary = start;
      }
      if (display === 0) {
        if (!plainFirst || c0 === 96 || c0 === 36 || c0 === 92) {
          const nextFenced = fenceStepSpan(fenced, source, start, lineEnd);
          if (nextFenced !== fenced) {
            fenced = nextFenced;
          } else if (fenced === 0) {
            let p = start;
            while (p < lineEnd && isJsWhitespace(source.charCodeAt(p))) p += 1;
            if (p + 1 < lineEnd) {
              const first = source.charCodeAt(p);
              const second = source.charCodeAt(p + 1);
              if (first === 36 && second === 36) {
                const closeIdx = source.indexOf("$$", p + 2);
                if (closeIdx < 0 || closeIdx + 1 >= lineEnd) display = 1;
              } else if (first === 92 && second === 91) {
                if (!endsWithDisplayBracketCloseSpan(source, p + 2, lineEnd)) display = 2;
              }
            }
          }
        }
      } else if (fenced === 0) {
        if (display === 1) {
          const close = source.indexOf("$$", start);
          if (close >= 0 && close + 1 < lineEnd) display = 0;
        } else if (endsWithDisplayBracketCloseSpan(source, start, lineEnd)) {
          display = 0;
        }
      }
      previousBlank = plainFirst ? false : isBlankLineSpan(source, start, lineEnd);
      start = newline + 1;
    }
    this.scanPos = start;
    this.scanFenced = fenced;
    this.scanDisplay = display;
    this.scanPrevBlank = previousBlank;
    this.scanBoundary = boundary;
    this.scanTailFences = tailFences;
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
        this.scanPos = -1;
        this.lastTailSource = undefined;
        this.lastTailClosedEnd = -1;
        return;
      }
    }
    const prevSource = this.source;
    const wasStreaming = this.streaming;
    this.streaming = streaming;
    let wasReset = false;
    if (messageAt !== this.messageAt || (this.closedEnd > 0 && !source.startsWith(this.closedPrefix))) {
      this.reset();
      wasReset = true;
    }
    this.messageAt = messageAt;
    const isPureAppend =
      !wasReset && prevSource.length > 0 && source.length >= prevSource.length && source.startsWith(prevSource);
    // Fast path: growing an open streaming code fence appends only inside the fence body.
    // Scan only the lines touched by the new delta; fall through to full parse whenever a line
    // could close the fence or look like an incomplete closing fence (`safeTail`).
    if (
      streaming &&
      wasStreaming &&
      this.openFence !== undefined &&
      isPureAppend &&
      source.length > prevSource.length
    ) {
      const { fenceChar, fenceLen, bodyStart, blockIndex } = this.openFence;
      const tailEntry = this.tail[blockIndex];
      if (tailEntry?.block.type === "code" && tailEntry.block.open === true) {
        const lineStart = Math.max(bodyStart, prevSource.lastIndexOf("\n") + 1);
        if (!completedLineClosesFence(source, lineStart, fenceChar, fenceLen)) {
          const deltaLen = source.length - prevSource.length;
          this.source = source;
          this.lastParsedLength = deltaLen;
          this.lastTailSource = undefined;
          this.lastTailClosedEnd = -1;
          if (this.scanPos < this.closedEnd) this.resetScanCursor(this.closedEnd);
          this.advanceScanCursor(source);
          const trailingFence = isFenceLineSpan(source, this.scanPos, source.length) ? 1 : 0;
          this.fenceOpen = ((this.closedFences + this.scanTailFences + trailingFence) & 1) === 1;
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
    if (!isPureAppend || this.scanPos < this.closedEnd) {
      this.resetScanCursor(this.closedEnd);
    }
    this.advanceScanCursor(source);
    const boundary = this.scanBoundary;
    if (boundary > this.closedEnd) {
      const prevClosedEnd = this.closedEnd;
      const closing = source.slice(prevClosedEnd, boundary);
      this.closed = [...this.closed, ...this.parse(closing, this.closed.length)];
      const addedFences = fenceLinesSpan(source, prevClosedEnd, boundary);
      this.closedFences += addedFences;
      this.closedEnd = boundary;
      this.closedPrefix = source.slice(0, boundary);
      this.scanTailFences -= addedFences;
      this.lastTailSource = undefined;
      this.lastTailClosedEnd = -1;
    }
    const rest = source.slice(this.closedEnd);
    // A boundary starts a line with a non-space character, so no fence line spans it and the
    // count of the whole source is the closed count plus the tail's.
    const trailingFence = isFenceLineSpan(source, this.scanPos, source.length) ? 1 : 0;
    this.fenceOpen = ((this.closedFences + this.scanTailFences + trailingFence) & 1) === 1;
    // `parse` already keeps each tail block's object when it draws the same.
    const parsedRest = streaming ? safeTail(rest) : rest;
    if (!fresh && parsedRest === this.lastTailSource && this.lastTailClosedEnd === this.closedEnd) {
      if (streaming && this.fenceOpen && this.tail.length > 0) {
        const lastIdx = this.tail.length - 1;
        const lastBlock = this.tail[lastIdx]!.block;
        if (lastBlock.type === "code" && lastBlock.open === true) {
          this.openFence = detectOpenFenceTail(source, this.closedEnd, parsedRest, lastBlock.code, lastIdx);
        }
      }
      return;
    }
    this.tail = this.parse(parsedRest, this.closed.length);
    this.lastTailSource = parsedRest;
    this.lastTailClosedEnd = this.closedEnd;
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
    this.lastTailSource = undefined;
    this.lastTailClosedEnd = -1;
    this.resetScanCursor(0);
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
  const len = source.length;
  if (from >= len) return from;
  const hasFences = source.indexOf("```", from) >= 0;
  const hasDisplay = source.indexOf("$$", from) >= 0 || source.indexOf("\\[", from) >= 0;

  // Fast backward scan when there are no code fences or display math blocks:
  // finds the last complete line following a blank line in O(tail) instead of scanning the full doc.
  if (!hasFences && !hasDisplay) {
    let lineEndNl = source.lastIndexOf("\n");
    while (lineEndNl > from) {
      const prevNl = source.lastIndexOf("\n", lineEndNl - 1);
      const start = prevNl < from ? from : prevNl + 1;
      if (start <= from) break;
      const lineEnd = lineEndNl > start && source.charCodeAt(lineEndNl - 1) === 13 ? lineEndNl - 1 : lineEndNl;
      if (
        start < lineEnd &&
        !isJsWhitespace(source.charCodeAt(start)) &&
        !isUnindentedListStartSpan(source, start, lineEnd)
      ) {
        const prevPrevNl = prevNl > from ? source.lastIndexOf("\n", prevNl - 1) : -1;
        const prevStart = prevPrevNl < from ? from : prevPrevNl + 1;
        const prevEnd = prevNl > prevStart && source.charCodeAt(prevNl - 1) === 13 ? prevNl - 1 : prevNl;
        if (isBlankLineSpan(source, prevStart, prevEnd)) return start;
      }
      lineEndNl = prevNl;
    }
    return from;
  }

  let boundary = from;
  let fenced = 0;
  let display: 0 | 1 | 2 = 0;
  // The closed end always follows a blank line.
  let previousBlank = true;
  let start = from;
  while (start < len) {
    // Inside a code fence, no boundary or display math can open: SIMD-jump straight to the next ```` ``` ````!
    if (fenced > 0) {
      const tickPos = source.indexOf("```", start);
      if (tickPos < 0) break;
      const newline = source.indexOf("\n", tickPos + 3);
      if (newline < 0) break;
      const prevNl = tickPos > start ? source.lastIndexOf("\n", tickPos - 1) : -1;
      const lineStart = prevNl < start ? start : prevNl + 1;
      const lineEnd = newline > lineStart && source.charCodeAt(newline - 1) === 13 ? newline - 1 : newline;
      fenced = fenceStepSpan(fenced, source, lineStart, lineEnd);
      // A line containing ```` ``` ```` is never blank.
      previousBlank = false;
      start = newline + 1;
      continue;
    }
    // Inside a display math block, no boundary or fence can open: SIMD-jump to the closer!
    if (display !== 0) {
      const markerPos = display === 1 ? source.indexOf("$$", start) : source.indexOf("\\]", start);
      if (markerPos < 0) break;
      const newline = source.indexOf("\n", markerPos + 2);
      if (newline < 0) break;
      const prevNl = markerPos > start ? source.lastIndexOf("\n", markerPos - 1) : -1;
      const lineStart = prevNl < start ? start : prevNl + 1;
      const lineEnd = newline > lineStart && source.charCodeAt(newline - 1) === 13 ? newline - 1 : newline;
      if (display === 1 || endsWithDisplayBracketCloseSpan(source, lineStart, lineEnd)) {
        display = 0;
      }
      previousBlank = false;
      start = newline + 1;
      continue;
    }
    const newline = source.indexOf("\n", start);
    if (newline < 0) break; // The last line is still streaming.
    const lineEnd = newline > start && source.charCodeAt(newline - 1) === 13 ? newline - 1 : newline;
    if (start === lineEnd) {
      previousBlank = true;
      start = newline + 1;
      continue;
    }
    const c0 = source.charCodeAt(start);
    const plainFirst = c0 > 32 && c0 < 160;
    if (
      start > from &&
      previousBlank &&
      (plainFirst || !isJsWhitespace(c0)) &&
      !isUnindentedListStartSpan(source, start, lineEnd)
    ) {
      boundary = start;
    }
    if (!plainFirst || c0 === 96 || c0 === 36 || c0 === 92) {
      const nextFenced = hasFences ? fenceStepSpan(0, source, start, lineEnd) : 0;
      if (nextFenced !== 0) {
        fenced = nextFenced;
      } else if (hasDisplay) {
        let p = start;
        while (p < lineEnd && isJsWhitespace(source.charCodeAt(p))) p += 1;
        if (p + 1 < lineEnd) {
          const first = source.charCodeAt(p);
          const second = source.charCodeAt(p + 1);
          if (first === 36 && second === 36) {
            const closeIdx = source.indexOf("$$", p + 2);
            if (closeIdx < 0 || closeIdx + 1 >= lineEnd) display = 1;
          } else if (first === 92 && second === 91) {
            if (!endsWithDisplayBracketCloseSpan(source, p + 2, lineEnd)) display = 2;
          }
        }
      }
    }
    previousBlank = plainFirst ? false : isBlankLineSpan(source, start, lineEnd);
    start = newline + 1;
  }
  return boundary;
}

/// The fence lines of `text`, counted the way Markdown counts them for an open fence.
export function fenceLines(text: string): number {
  return fenceLinesSpan(text, 0, text.length);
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
  const fenceCode = fenceChar.charCodeAt(0);
  let start = from;
  while (start < source.length) {
    const nl = source.indexOf("\n", start);
    if (nl < 0) break;
    let i = start;
    let spaces = 0;
    while (i < nl && source.charCodeAt(i) === 32 && spaces < 3) {
      i += 1;
      spaces += 1;
    }
    if (i < nl && source.charCodeAt(i) === fenceCode) {
      let count = 0;
      while (i + count < nl && source.charCodeAt(i + count) === fenceCode) count += 1;
      let rest = i + count;
      while (rest < nl) {
        const c = source.charCodeAt(rest);
        if (c !== 32 && c !== 9 && c !== 13) break;
        rest += 1;
      }
      if (rest === nl && count >= fenceLen) return true;
    }
    start = nl + 1;
  }
  return false;
}

/// Exact mirror of `safeTail.ts`'s open-fence trailing-line hold (`^\s*(?:`{1,fence}[^`]*)?$`).
function isHeldOpenFenceLine(line: string, fenceChar: string, fenceLen: number): boolean {
  const len = line.length;
  let i = 0;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 13) break;
    i += 1;
  }
  if (i === len) return true;
  if (fenceChar !== "`" || line.charCodeAt(i) !== 96) return false;
  let count = 0;
  while (i + count < len && line.charCodeAt(i + count) === 96) count += 1;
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
    if (source.charCodeAt(bodyStart - 1) !== 10) return undefined;
  } else {
    // Fence just opened (` ```lang\n`), so `parsedRest` ends on the opener line and body starts after its `\n`.
    const afterOpener = from + parsedRest.length;
    if (source.charCodeAt(afterOpener) === 10) bodyStart = afterOpener + 1;
    else if (afterOpener > from && source.charCodeAt(afterOpener - 1) === 10) bodyStart = afterOpener;
    else return undefined;
  }
  const openerStart = Math.max(from, source.lastIndexOf("\n", bodyStart - 2) + 1);
  let openerEnd = bodyStart - 1;
  if (openerEnd > openerStart && source.charCodeAt(openerEnd - 1) === 13) openerEnd -= 1;
  let i = openerStart;
  let spaces = 0;
  while (i < openerEnd && source.charCodeAt(i) === 32 && spaces < 3) {
    i += 1;
    spaces += 1;
  }
  if (i + 2 >= openerEnd) return undefined;
  const fc = source.charCodeAt(i);
  if (fc !== 96 && fc !== 126) return undefined;
  let count = 0;
  while (i + count < openerEnd && source.charCodeAt(i + count) === fc) count += 1;
  if (count < 3) return undefined;
  return { fenceChar: fc === 96 ? "`" : "~", fenceLen: count, bodyStart, blockIndex };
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

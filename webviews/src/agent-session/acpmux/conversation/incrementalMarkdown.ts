// Incremental parsing of a streaming agent message. A delta only appends text, so every block
// before the last safe boundary is final: it is parsed once, keeps its object (so a memoized block
// never renders again) and its key. Inside long streaming blocks (open code fences, GFM tables,
// top-level lists) completed prefix lines/rows/items are also sealed incrementally so every delta
// stays O(1) instead of re-parsing the entire growing block.
import { type Align, type MdBlock, type MdListItem, parseMarkdown, TABLE_DELIMITER, tableCells } from "./markdownModel";
import { fenceStep } from "./fenceRule";
import { isHeldFenceTail, safeTail } from "./safeTail";
import { decorateTimes } from "./timeHoverModel";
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

/// Tests: clear the in-memory finished-message parse cache to simulate a fresh page/relaunch.
export function clearWholeParsesForTest(): void {
  wholeParses.clear();
  wholeChars = 0;
}

const LIST_START = /^(\s*)([-*+]|\d+[.)])\s+/;
const HEADING_START = /^#{1,6}\s/;
const TOP_FENCE_OPEN = /^`{3,}[^\s`]*[^`]*$/;
const FENCE_LINE_START = /^\s*```/;
const RULE_LINE_SINGLE = /^\s*([-*_])(\s*\1){2,}\s*$/;
const DISPLAY_OPEN = /^\s*\\\[/;
const DISPLAY_CLOSE = /\\\]\s*$/;
/// A line opening a `$$` display that does not close on it (Markdown.tsx displayMath).
const DOLLARS_OPEN = /^\s*\$\$(?!.*\$\$)/;
const DOLLARS_CLOSE = /\$\$/;
/// A code line of backticks that cannot close the fence, held until its line ends (safeTail.ts).
const HELD_TICK_LINE = /^\s*`+[^`]*$/;

/// An open fence that is the tail's last block: the blocks before it (parsed with it once, when it
/// opened) and the start of its body, the line after the fence line that opened it.
type CodeTailCache = {
  kind: "code";
  key: string;
  lang: string;
  bodyStart: number;
  prefixBlocks: KeyedBlock[];
  lastBlock: KeyedBlock;
};

type TableTailCache = {
  kind: "table";
  key: string;
  header: string[];
  align: Align[];
  rows: string[][];
  rowsPos: number;
  boldParity: 0 | 1;
  tickParity: 0 | 1;
  lastBlock: KeyedBlock;
};

type ListTailCache = {
  kind: "list";
  prefixBlocks: KeyedBlock[];
  listKey: string;
  ordered: boolean;
  start: number;
  base: number;
  sealedItems: MdListItem[];
  activeItemStart: number;
  checkedPos: number;
  prevBlankCount: number;
  boldParity: 0 | 1;
  tickParity: 0 | 1;
  lastListBlock: KeyedBlock;
  lastSealedCount: number;
  lastActiveItems: readonly MdListItem[];
};

type TailCache = CodeTailCache | TableTailCache | ListTailCache;

function samePrefix(a: string, b: string, len: number): boolean {
  if (a.length < len || b.length < len) return false;
  return a.slice(0, len) === b.slice(0, len);
}

function indentOf(line: string): number {
  let width = 0;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line.charCodeAt(i);
    if (ch === 32) width += 1;
    else if (ch === 9) width += 4;
    else if (ch === 13 || ch === 10 || ch === 11 || ch === 12 || ch === 160) width += 1;
    else break;
  }
  return width;
}

function updateLineParity(
  line: string,
  boldParity: 0 | 1,
  tickParity: 0 | 1,
): { boldParity: 0 | 1; tickParity: 0 | 1 } {
  if (line.length === 0) return { boldParity: 0, tickParity: 0 };
  if (RULE_LINE_SINGLE.test(line)) return { boldParity, tickParity };
  if (line.includes("**")) {
    const stars = line.match(/\*\*/g)?.length ?? 0;
    if (stars % 2 === 1) boldParity = boldParity === 0 ? 1 : 0;
    if (line.includes("`")) {
      const ticks = line.replace(/\*\*/g, "").match(/`/g)?.length ?? 0;
      if (ticks % 2 === 1) tickParity = tickParity === 0 ? 1 : 0;
    }
  } else if (line.includes("`")) {
    let ticks = 0;
    for (let i = 0; i < line.length; i += 1) {
      if (line.charCodeAt(i) === 96) ticks += 1;
    }
    if (ticks % 2 === 1) tickParity = tickParity === 0 ? 1 : 0;
  }
  return { boldParity, tickParity };
}

function parityAfterLastDoubleNewline(text: string): { boldParity: 0 | 1; tickParity: 0 | 1 } {
  const from = text.lastIndexOf("\n\n");
  const segment = from < 0 ? text : text.slice(from + 2);
  let boldParity: 0 | 1 = 0;
  let tickParity: 0 | 1 = 0;
  let start = 0;
  while (start < segment.length) {
    const nl = segment.indexOf("\n", start);
    const end = nl < 0 ? segment.length : nl;
    const next = updateLineParity(segment.slice(start, end), boldParity, tickParity);
    boldParity = next.boldParity;
    tickParity = next.tickParity;
    if (nl < 0) break;
    start = nl + 1;
  }
  return { boldParity, tickParity };
}

function parseAlignRow(delimiter: string): Align[] {
  return tableCells(delimiter).map<Align>((c) =>
    c.startsWith(":") && c.endsWith(":") ? "center" : c.endsWith(":") ? "right" : c.startsWith(":") ? "left" : null,
  );
}

/**
 * Parses a growing Markdown text the way `parseMarkdown` parses it whole. A boundary is the start
 * of a complete line that follows a blank line (or a tight top-level heading/fence outside a
 * fence, display math, or table) and starts a block on its own. The parser never joins blocks
 * across such a line, so the text before it parses the same alone.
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
  private tail: KeyedBlock[] = [];
  /// Counts the times the closed blocks were dropped or replaced by another text's: within one
  /// generation the closed text only grows, so a scan of it (replyScan.ts) only adds to what it read.
  private generation = 0;
  /// The fence lines before `closedEnd`, counted as `fenceLines` counts them. It can be odd: a
  /// fence line inside a `$$` display counts here but does not open a fence for the boundary.
  private closedFences = 0;
  /// Incremental scanner state for `source[closedEnd .. scanPos)`. `tailSynced` is false after a
  /// whole-parse cache restore so growing a restored parser re-syncs from `closedEnd` once.
  private tailSynced = true;
  private scanPos = 0;
  private scanFenced = 0;
  private scanDisplay = false;
  private scanCloser: RegExp = DISPLAY_CLOSE;
  private scanPrevBlank = true;
  private scanPrevHasPipe = false;
  private scanHasCR = false;
  private scanFences = 0;
  /// Where the body of the fence open at `scanPos` starts (-1 when none is open).
  private scanFenceBody = -1;
  /// A display equation (`$$`, `\[`) opened in this generation. Its lines can parse apart from the
  /// scanner's view of them (a fence line inside one, a closer with text after it), so the text then
  /// takes no tight boundaries and no fence cache, and a finished text is checked against a whole parse.
  private sawDisplay = false;
  private tailCache: TailCache | null = null;
  /// The source has an odd number of fence lines: its last block is a fence still arriving.
  fenceOpen = false;
  /// The characters the last update parsed (for tests and the debug perf report).
  lastParsedLength = 0;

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
        this.tail = known.tail;
        this.closedFences = known.closedFences;
        this.fenceOpen = known.fenceOpen;
        this.tailSynced = false;
        this.tailCache = null;
        // What the restored text holds is not known without reading it; grown, it parses carefully.
        this.sawDisplay = true;
        return;
      }
    }
    const appended =
      this.tailSynced &&
      this.source !== "" &&
      messageAt === this.messageAt &&
      source.length >= this.source.length &&
      source.startsWith(this.source);
    this.streaming = streaming;
    if (!appended) {
      if (messageAt !== this.messageAt || (this.closedEnd > 0 && !samePrefix(source, this.source, this.closedEnd))) {
        this.reset();
      } else {
        this.resetTailState();
      }
    }
    this.messageAt = messageAt;
    this.source = source;
    this.lastParsedLength = 0;

    // Advance the line scanner only across newly completed lines from `scanPos`.
    let boundary = this.closedEnd;
    let boundaryFences = 0;
    let start = this.scanPos;
    while (start < source.length) {
      const newline = source.indexOf("\n", start);
      if (newline < 0) break; // The last line is still streaming.
      const rawLine = source.slice(start, newline);
      const hasCR = rawLine.endsWith("\r");
      if (hasCR) this.scanHasCR = true;
      const line = hasCR ? rawLine.slice(0, -1) : rawLine;
      if (start > this.closedEnd && this.scanFenced === 0 && !this.scanDisplay) {
        const blankBoundary = this.scanPrevBlank && /^\S/.test(line) && !LIST_START.test(line);
        const tightBoundary =
          !this.sawDisplay &&
          !this.scanPrevBlank &&
          !this.scanPrevHasPipe &&
          !line.includes("|") &&
          (HEADING_START.test(line) || TOP_FENCE_OPEN.test(line));
        if (blankBoundary || tightBoundary) {
          boundary = start;
          boundaryFences = this.scanFences;
        }
      }
      if (FENCE_LINE_START.test(line)) this.scanFences += 1;
      const fenced = this.scanDisplay ? this.scanFenced : fenceStep(this.scanFenced, line);
      if (fenced !== this.scanFenced) {
        this.scanFenceBody = this.scanFenced === 0 ? newline + 1 : -1;
        this.scanFenced = fenced;
      } else if (this.scanFenced === 0) {
        if (this.scanDisplay) this.scanDisplay = !this.scanCloser.test(line);
        else if (DOLLARS_OPEN.test(line))
          [this.scanDisplay, this.scanCloser, this.sawDisplay] = [true, DOLLARS_CLOSE, true];
        else if (DISPLAY_OPEN.test(line)) {
          this.scanDisplay = !DISPLAY_CLOSE.test(line.replace(DISPLAY_OPEN, ""));
          this.scanCloser = DISPLAY_CLOSE;
          this.sawDisplay = true;
        }
      }
      this.scanPrevBlank = !line.trim();
      this.scanPrevHasPipe = !this.scanPrevBlank && line.includes("|");
      start = newline + 1;
    }
    this.scanPos = start;

    if (boundary > this.closedEnd) {
      const closing = source.slice(this.closedEnd, boundary);
      this.closed = [...this.closed, ...this.parse(closing, this.closed.length)];
      this.closedFences += boundaryFences;
      this.scanFences -= boundaryFences;
      this.closedEnd = boundary;
      this.tailCache = null;
      this.scanHasCR = source.indexOf("\r", this.closedEnd) >= 0;
    }

    const trailingLine = source.slice(this.scanPos);
    // A boundary starts a line with a non-space character, so no fence line spans it and the
    // count of the whole source is closedFences + complete tail fence lines + trailing line.
    const trailingFence = FENCE_LINE_START.test(trailingLine) ? 1 : 0;
    this.fenceOpen = (this.closedFences + this.scanFences + trailingFence) % 2 === 1;

    const incrementalTail = this.tryIncrementalTail(source, trailingLine, streaming);
    if (incrementalTail !== null) {
      this.tail = incrementalTail;
    } else {
      const rest = source.slice(this.closedEnd);
      // `parse` already keeps each tail block's object when it draws the same.
      this.tail = this.parse(streaming ? safeTail(rest) : rest, this.closed.length);
      this.seedTailCache(source, trailingLine, streaming);
    }

    // A finished text with a display equation draws what a whole parse draws: its boundaries were
    // taken by the scanner's reading of the display, which the parser's can differ from.
    if (!streaming && this.sawDisplay) this.matchWholeParse(source);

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
    this.tail = [];
    this.closedFences = 0;
    this.sawDisplay = false;
    this.resetTailState();
  }

  /// Replaces the blocks with a whole parse of `source` when they differ from it (blocks that draw
  /// the same keep their objects), and scans again from the start on the next update.
  private matchWholeParse(source: string): void {
    const whole = parseMarkdown(source, { messageAt: this.messageAt });
    const drawn = [...this.closed, ...this.tail];
    this.lastParsedLength += source.length;
    if (whole.length === drawn.length && whole.every((block, index) => sameBlock(block, drawn[index]!.block))) return;
    this.generation += 1;
    this.tail = whole.map((block, index) => {
      const old = drawn[index];
      return old && sameBlock(old.block, block) ? old : { key: String(index), block };
    });
    this.closed = [];
    this.closedEnd = 0;
    this.closedFences = 0;
    this.resetTailState();
  }

  private resetTailState(): void {
    this.tailSynced = true;
    this.scanPos = this.closedEnd;
    this.scanFenced = 0;
    this.scanDisplay = false;
    this.scanCloser = DISPLAY_CLOSE;
    this.scanPrevBlank = true;
    this.scanPrevHasPipe = false;
    this.scanHasCR = false;
    this.scanFences = 0;
    this.scanFenceBody = -1;
    this.tailCache = null;
  }

  /// Fast O(1) incremental tail updates for open code fences, growing GFM tables, and growing
  /// top-level lists. Returns `null` to fall back to the full tail parse whenever an edge case
  /// (CRLF, display math, odd inline parity, or block close) occurs.
  private tryIncrementalTail(source: string, trailingLine: string, streaming: boolean): KeyedBlock[] | null {
    if (this.scanHasCR || this.scanDisplay || trailingLine.includes("\r")) {
      this.tailCache = null;
      return null;
    }

    // 1. Open fenced code block: scanner already confirmed `scanFenced > 0` up to `scanPos`. The
    // cache holds only for the fence it was seeded on (another can close and open in one delta).
    if (this.scanFenced > 0) {
      const cache = this.tailCache;
      if (
        (!streaming && fenceStep(this.scanFenced, trailingLine) === 0) ||
        cache?.kind !== "code" ||
        cache.bodyStart !== this.scanFenceBody
      ) {
        this.tailCache = null;
        return null;
      }
      const code = this.openCode(source, cache.bodyStart, trailingLine, streaming);
      this.lastParsedLength += trailingLine.length;
      if (cache.lastBlock.block.type !== "code" || cache.lastBlock.block.code !== code) {
        cache.lastBlock = { key: cache.key, block: { type: "code", lang: cache.lang, code, open: true } };
      }
      return cache.prefixBlocks.length === 0 ? [cache.lastBlock] : [...cache.prefixBlocks, cache.lastBlock];
    }

    if (this.tailCache?.kind === "code") {
      // Fence just closed on a complete line; parse the closed fence once via normal tail path.
      this.tailCache = null;
      return null;
    }

    // 2. Growing GFM table: parse only newly completed rows, reusing all prior rows verbatim.
    if (this.tailCache?.kind === "table") {
      const cache = this.tailCache;
      let rowsGrew = false;
      let pos = cache.rowsPos;
      while (pos < this.scanPos) {
        const nl = source.indexOf("\n", pos);
        if (nl < 0) break;
        const line = source.slice(pos, nl);
        if (!line.trim() || !line.includes("|")) {
          this.tailCache = null;
          return null;
        }
        const cells = tableCells(line);
        const decorated =
          this.messageAt === undefined ? cells : cells.map((cell) => decorateTimes(cell, this.messageAt));
        cache.rows.push(decorated);
        const nextParity = updateLineParity(line, cache.boldParity, cache.tickParity);
        cache.boldParity = nextParity.boldParity;
        cache.tickParity = nextParity.tickParity;
        this.lastParsedLength += line.length + 1;
        rowsGrew = true;
        pos = nl + 1;
      }
      cache.rowsPos = pos;

      if (streaming) {
        if (cache.boldParity !== 0 || cache.tickParity !== 0) return null;
        if (trailingLine !== "" && !/^\s*\|/.test(trailingLine)) return null;
        if (rowsGrew) {
          cache.lastBlock = {
            key: cache.key,
            block: { type: "table", align: cache.align, header: cache.header, rows: cache.rows.slice() },
          };
        }
        return [cache.lastBlock];
      }
      if (trailingLine === "") {
        if (rowsGrew) {
          cache.lastBlock = {
            key: cache.key,
            block: { type: "table", align: cache.align, header: cache.header, rows: cache.rows.slice() },
          };
        }
        return [cache.lastBlock];
      }
      if (!trailingLine.trim() || !trailingLine.includes("|")) return null;
      const cells = tableCells(trailingLine);
      const lastRow = this.messageAt === undefined ? cells : cells.map((cell) => decorateTimes(cell, this.messageAt));
      this.lastParsedLength += trailingLine.length;
      const block: MdBlock = {
        type: "table",
        align: cache.align,
        header: cache.header,
        rows: [...cache.rows, lastRow],
      };
      return [sameBlock(cache.lastBlock.block, block) ? cache.lastBlock : { key: cache.key, block }];
    }

    // 3. Growing top-level list: seal each completed item once and parse only the active item.
    if (this.tailCache?.kind === "list") {
      const cache = this.tailCache;
      let pos = cache.checkedPos;
      while (pos < this.scanPos) {
        const nl = source.indexOf("\n", pos);
        if (nl < 0) break;
        const line = source.slice(pos, nl);
        if (!line.trim()) {
          cache.prevBlankCount += 1;
          if (cache.prevBlankCount >= 2) {
            this.tailCache = null;
            return null;
          }
        } else {
          const m = LIST_START.exec(line);
          const ind = indentOf(line);
          if (m && ind === cache.base && /\d/.test(m[2]!) === cache.ordered) {
            const itemText = source.slice(cache.activeItemStart, pos);
            this.lastParsedLength += itemText.length;
            const parsed = parseMarkdown(itemText, { messageAt: this.messageAt });
            if (parsed.length !== 1 || parsed[0]!.type !== "list" || parsed[0]!.items.length !== 1) {
              this.tailCache = null;
              return null;
            }
            cache.sealedItems.push(parsed[0]!.items[0]!);
            const nextParity = updateTextParity(itemText, cache.boldParity, cache.tickParity);
            cache.boldParity = nextParity.boldParity;
            cache.tickParity = nextParity.tickParity;
            cache.activeItemStart = pos;
            cache.prevBlankCount = 0;
          } else if (ind > cache.base && cache.prevBlankCount === 0) {
            // Indented nested line belonging to the active list item.
          } else {
            this.tailCache = null;
            return null;
          }
        }
        pos = nl + 1;
      }
      cache.checkedPos = pos;

      if (streaming && (cache.boldParity !== 0 || cache.tickParity !== 0)) return null;

      const activeRaw = source.slice(cache.activeItemStart);
      const activeSafe = streaming ? safeTail(activeRaw) : activeRaw;
      this.lastParsedLength += activeSafe.length;
      const activeBlocks = activeSafe ? parseMarkdown(activeSafe, { messageAt: this.messageAt }) : [];
      if (activeBlocks.length === 0) {
        const unchanged = cache.lastSealedCount === cache.sealedItems.length && cache.lastActiveItems.length === 0;
        if (!unchanged) {
          cache.lastListBlock = {
            key: cache.listKey,
            block: {
              type: "list",
              ordered: cache.ordered,
              start: cache.start,
              items: cache.sealedItems.slice(),
            },
          };
          cache.lastSealedCount = cache.sealedItems.length;
          cache.lastActiveItems = [];
        }
        return [...cache.prefixBlocks, cache.lastListBlock];
      }
      const first = activeBlocks[0]!;
      if (first.type !== "list" || first.ordered !== cache.ordered) return null;
      const unchanged =
        cache.lastSealedCount === cache.sealedItems.length && sameListItems(cache.lastActiveItems, first.items);
      if (!unchanged) {
        cache.lastListBlock = {
          key: cache.listKey,
          block: {
            type: "list",
            ordered: cache.ordered,
            start: cache.start,
            items: [...cache.sealedItems, ...first.items],
          },
        };
        cache.lastSealedCount = cache.sealedItems.length;
        cache.lastActiveItems = first.items;
      }
      const keyed = cache.lastListBlock;
      if (activeBlocks.length === 1) {
        return [...cache.prefixBlocks, keyed];
      }
      const extraStart = this.closed.length + cache.prefixBlocks.length + 1;
      const extras = activeBlocks.slice(1).map((extra, idx) => ({
        key: String(extraStart + idx),
        block: extra,
      }));
      return [...cache.prefixBlocks, keyed, ...extras];
    }

    return null;
  }

  /// The open fence's code as the tail draws it: streaming, a closer still being typed is held with
  /// the newline before it, and a line of backticks that cannot close it is held until it ends
  /// (safeTail.ts).
  private openCode(source: string, bodyStart: number, trailingLine: string, streaming: boolean): string {
    if (!streaming) return source.slice(bodyStart);
    if (isHeldFenceTail(trailingLine, this.scanFenced))
      return source.slice(bodyStart, Math.max(bodyStart, this.scanPos - 1));
    if (HELD_TICK_LINE.test(trailingLine)) return source.slice(bodyStart, this.scanPos);
    return source.slice(bodyStart);
  }

  /// A cache for the open fence the tail just parsed to, when it is the tail's last block and the
  /// cache draws it as that parse did.
  private initCodeTailCache(source: string, trailingLine: string, streaming: boolean): CodeTailCache | null {
    const bodyStart = this.scanFenceBody;
    const last = this.tail.at(-1);
    if (bodyStart <= this.closedEnd || !last || last.block.type !== "code" || !last.block.open) return null;
    if (last.block.code !== this.openCode(source, bodyStart, trailingLine, streaming)) return null;
    return {
      kind: "code",
      key: last.key,
      lang: last.block.lang,
      bodyStart,
      prefixBlocks: this.tail.slice(0, -1),
      lastBlock: last,
    };
  }

  /// Seed incremental table/list cache once a normal tail parse sees a growing table or list.
  private seedTailCache(source: string, trailingLine: string, streaming: boolean): void {
    if (this.scanHasCR || this.scanDisplay || trailingLine.includes("\r")) return;
    if (this.tailCache !== null || this.tail.length === 0) return;
    if (this.scanFenced > 0) {
      if (!this.sawDisplay) this.tailCache = this.initCodeTailCache(source, trailingLine, streaming);
      return;
    }
    if (this.scanPos <= this.closedEnd) return;

    const lastEntry = this.tail.at(-1)!;
    if (this.tail.length === 1 && lastEntry.block.type === "table" && lastEntry.block.rows.length >= 1) {
      this.tailCache = this.initTableTailCache(source, lastEntry);
      return;
    }
    if (lastEntry.block.type === "list" && lastEntry.block.items.length >= 2) {
      this.tailCache = this.initListTailCache(source, lastEntry);
    }
  }

  private initTableTailCache(source: string, entry: KeyedBlock): TableTailCache | null {
    if (entry.block.type !== "table") return null;
    let pos = this.closedEnd;
    let headerLine: string | null = null;
    let delimLine: string | null = null;
    let tableStart = -1;
    let bodyStart = -1;
    while (pos < this.scanPos) {
      const nl = source.indexOf("\n", pos);
      if (nl < 0) return null;
      const line = source.slice(pos, nl);
      if (headerLine === null) {
        if (!line.trim()) {
          pos = nl + 1;
          continue;
        }
        if (!line.includes("|")) return null;
        headerLine = line;
        tableStart = pos;
        pos = nl + 1;
        continue;
      }
      if (delimLine === null) {
        if (!TABLE_DELIMITER.test(line)) return null;
        delimLine = line;
        bodyStart = nl + 1;
        pos = nl + 1;
        continue;
      }
      if (!line.trim() || !line.includes("|")) return null;
      pos = nl + 1;
    }
    if (headerLine === null || delimLine === null || bodyStart < 0) return null;
    const headerCells = tableCells(headerLine);
    const delimCells = tableCells(delimLine);
    if (headerCells.length !== delimCells.length) return null;
    // Parse complete body rows from `bodyStart .. scanPos` so cache matches complete lines only.
    const rows: string[][] = [];
    let rowPos = bodyStart;
    while (rowPos < this.scanPos) {
      const nl = source.indexOf("\n", rowPos);
      if (nl < 0) break;
      const line = source.slice(rowPos, nl);
      const cells = tableCells(line);
      rows.push(this.messageAt === undefined ? cells : cells.map((c) => decorateTimes(c, this.messageAt)));
      rowPos = nl + 1;
    }
    if (rows.length === 0) return null;
    const header =
      this.messageAt === undefined ? headerCells : headerCells.map((c) => decorateTimes(c, this.messageAt));
    const align = parseAlignRow(delimLine);
    const { boldParity, tickParity } = parityAfterLastDoubleNewline(source.slice(tableStart, this.scanPos));
    const completeBlock: MdBlock = { type: "table", align, header, rows: rows.slice() };
    const lastBlock = sameBlock(entry.block, completeBlock) ? entry : { key: entry.key, block: completeBlock };
    return {
      kind: "table",
      key: entry.key,
      header,
      align,
      rows,
      rowsPos: this.scanPos,
      boldParity,
      tickParity,
      lastBlock,
    };
  }

  private initListTailCache(source: string, entry: KeyedBlock): ListTailCache | null {
    if (entry.block.type !== "list") return null;
    const { ordered, start } = entry.block;
    // Locate the contiguous top-level list ending at `scanPos`.
    let listStart = -1;
    let base = -1;
    let itemStarts: number[] = [];
    let prevBlankCount = 0;
    let pos = this.closedEnd;
    while (pos < this.scanPos) {
      const nl = source.indexOf("\n", pos);
      if (nl < 0) break;
      const line = source.slice(pos, nl);
      if (!line.trim()) {
        if (listStart >= 0) {
          prevBlankCount += 1;
          if (prevBlankCount >= 2) {
            listStart = -1;
            base = -1;
            itemStarts = [];
            prevBlankCount = 0;
          }
        }
        pos = nl + 1;
        continue;
      }
      const m = LIST_START.exec(line);
      const ind = indentOf(line);
      if (listStart < 0) {
        if (m && /\d/.test(m[2]!) === ordered) {
          listStart = pos;
          base = ind;
          itemStarts = [pos];
          prevBlankCount = 0;
        }
      } else if (m && ind === base && /\d/.test(m[2]!) === ordered) {
        itemStarts.push(pos);
        prevBlankCount = 0;
      } else if (ind > base && prevBlankCount === 0) {
        // Nested content inside current item.
      } else {
        // Previous list ended; check if this line starts a fresh list of the same kind.
        if (m && /\d/.test(m[2]!) === ordered) {
          listStart = pos;
          base = ind;
          itemStarts = [pos];
          prevBlankCount = 0;
        } else {
          listStart = -1;
          base = -1;
          itemStarts = [];
          prevBlankCount = 0;
        }
      }
      pos = nl + 1;
    }
    if (listStart < 0 || itemStarts.length < 2) return null;
    // Verify the prefix before `listStart` matches `this.tail.slice(0, -1)` identically.
    const prefixBlocks = this.tail.slice(0, -1);
    const prefixCheck = parseMarkdown(source.slice(this.closedEnd, listStart), { messageAt: this.messageAt });
    if (prefixCheck.length !== prefixBlocks.length) return null;
    for (let i = 0; i < prefixBlocks.length; i += 1) {
      if (!sameBlock(prefixBlocks[i]!.block, prefixCheck[i]!)) return null;
    }
    // Parse all items before the last started complete item into `sealedItems`.
    const activeItemStart = itemStarts.at(-1)!;
    const sealedParsed = parseMarkdown(source.slice(listStart, activeItemStart), { messageAt: this.messageAt });
    if (sealedParsed.length !== 1 || sealedParsed[0]!.type !== "list" || sealedParsed[0]!.ordered !== ordered) {
      return null;
    }
    const sealedItems = sealedParsed[0]!.items;
    if (sealedItems.length !== itemStarts.length - 1) return null;
    const { boldParity, tickParity } = parityAfterLastDoubleNewline(source.slice(this.closedEnd, activeItemStart));
    return {
      kind: "list",
      prefixBlocks,
      listKey: entry.key,
      ordered,
      start,
      base,
      sealedItems,
      activeItemStart,
      checkedPos: this.scanPos,
      prevBlankCount,
      boldParity,
      tickParity,
      lastListBlock: entry,
      lastSealedCount: sealedItems.length,
      lastActiveItems: entry.block.items.slice(sealedItems.length),
    };
  }

  private parse(text: string, first: number): KeyedBlock[] {
    this.lastParsedLength += text.length;
    return parseMarkdown(text, { messageAt: this.messageAt }).map((block, index) => {
      const key = String(first + index);
      // A tail block that closes now keeps the object it had, so it does not render again.
      const atIndex = this.tail[index];
      const open = atIndex?.key === key ? atIndex : this.tail.find((entry) => entry.key === key);
      return open && sameBlock(open.block, block) ? open : { key, block };
    });
  }
}

function updateTextParity(
  text: string,
  boldParity: 0 | 1,
  tickParity: 0 | 1,
): { boldParity: 0 | 1; tickParity: 0 | 1 } {
  const doubleNl = text.lastIndexOf("\n\n");
  let start = 0;
  if (doubleNl >= 0) {
    boldParity = 0;
    tickParity = 0;
    start = doubleNl + 2;
  }
  while (start < text.length) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? text.length : nl;
    const next = updateLineParity(text.slice(start, end), boldParity, tickParity);
    boldParity = next.boldParity;
    tickParity = next.tickParity;
    if (nl < 0) break;
    start = nl + 1;
  }
  return { boldParity, tickParity };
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

function sameListItems(a: readonly MdListItem[], b: readonly MdListItem[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const ai = a[i]!;
    const bi = b[i]!;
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

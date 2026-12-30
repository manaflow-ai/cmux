// What a finished thought draws (Leo 2026-10-20, as Claude Desktop and Codex do): consecutive
// thoughts in one step are one row, and a thought with nothing to read draws no row at all.
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { keptPrefix, noteKeptPrefix, PrefixFlatCache, type PrefixFlat } from "./prefixFlatMap";
import { RowMemo } from "../../shared/rowMemo";
import { inlineThoughtRows } from "./inlineThoughts";

/// A thought shorter than this many characters (trimmed)...
export const QUIET_THOUGHT_CHARS = 40;
/// ...that took under this long, or is undated, draws no row once done: a "Thought" over one
/// short line says nothing the reply does not.
export const QUIET_THOUGHT_MS = 1000;

/// An agent thought (not a tool call's item).
export const isThought = (item: AcpmuxActivity) => item.kind === "thought" && !item.tool;

/// How long the agent thought, from the thought's first chunk to its latest (direct.ts
/// appendThought), never negative: events out of order can date the latest before the first.
export function thoughtDuration(item: AcpmuxActivity): number | undefined {
  if (item.startedAt === undefined || item.endedAt === undefined) return undefined;
  return Math.max(0, item.endedAt - item.startedAt);
}

/// A thought that draws no row once done: empty or only whitespace (Claude's `display: "omitted"`
/// and redacted thinking reach the pane with no text, if at all), or under QUIET_THOUGHT_CHARS that
/// took under QUIET_THOUGHT_MS or is undated.
export function isQuietThought(item: AcpmuxActivity): boolean {
  const text = item.text.trim();
  if (!text) return true;
  if (text.length >= QUIET_THOUGHT_CHARS || hasThoughtHeading(text)) return false;
  const ms = thoughtDuration(item);
  return ms === undefined || ms < QUIET_THOUGHT_MS;
}

/// Consecutive thoughts as one: their texts a blank line apart, dated from the first's start for
/// the sum of their durations (the time between them, such as a call a permission ask holds out of
/// the transcript, is not thinking). `items` itself when no two thoughts touch.
const EMPTY_THOUGHT_ROWS: readonly AcpmuxRow[] = [];

export function mergeThoughts(items: readonly AcpmuxActivity[]): readonly AcpmuxActivity[] {
  const len = items.length;
  let hasAdjacent = false;
  for (let i = 1; i < len; i += 1) {
    if (isThought(items[i]!) && isThought(items[i - 1]!)) {
      hasAdjacent = true;
      break;
    }
  }
  if (!hasAdjacent) return items;
  const out: AcpmuxActivity[] = [];
  for (let i = 0; i < len; i += 1) {
    const item = items[i]!;
    const last = out.length > 0 ? out[out.length - 1] : undefined;
    if (!last || !isThought(item) || !isThought(last)) {
      out.push(item);
      continue;
    }
    const a = last.text.trim();
    const b = item.text.trim();
    const text = a && b ? `${a}\n\n${b}` : a || b;
    const before = thoughtDuration(last);
    const after = thoughtDuration(item);
    const ms = before === undefined && after === undefined ? undefined : (before ?? 0) + (after ?? 0);
    const startedAt = last.startedAt ?? item.startedAt;
    const nextItem: AcpmuxActivity = { ...last, text };
    if (ms !== undefined && startedAt !== undefined) {
      nextItem.startedAt = startedAt;
      nextItem.endedAt = startedAt + ms;
    }
    out[out.length - 1] = nextItem;
  }
  return out;
}

/// A changed row takes a fractional version no row reaches by itself, one for each `keepLast`, so
/// the transcript draws it again when its turn stops working (permissions/askRows.ts adds 0.5).
/// `hide`: every thought goes, not just the quiet ones (the chat's Normal level, `withoutThoughts`),
/// save the last of a live row: the live line reads it ("Thinking" and the turn's heard clock).
function shapeRow(row: AcpmuxRow, keepLast: boolean, hide: boolean): AcpmuxRow | null {
  const items = row.items;
  if (!items) return row;
  let anyThought = false;
  for (let i = 0; i < items.length; i += 1) {
    if (isThought(items[i]!)) {
      anyThought = true;
      break;
    }
  }
  if (!anyThought) return row;
  const merged = mergeThoughts(items);
  const lastIdx = merged.length - 1;
  let kept: AcpmuxActivity[] | undefined;
  for (let i = 0; i < merged.length; i += 1) {
    const item = merged[i]!;
    const keep = !isThought(item) || (!hide && !isQuietThought(item)) || (keepLast && i === lastIdx);
    if (!keep) {
      if (!kept) kept = merged.slice(0, i);
    } else if (kept) {
      kept.push(item);
    }
  }
  if (!kept && merged === items) return row;
  const finalItems = kept ?? (merged as AcpmuxActivity[]);
  if (finalItems.length === 0) return null;
  return { ...row, items: finalItems, version: row.version + (keepLast ? 0.25 : 0.125) };
}

/// One way of shaping the transcript's thoughts (`withoutQuietThoughts`, `withoutThoughts`), with
/// its own caches: each keeps its last pass, so a chat that switches level reads its rows once.
function thoughtShaper(hide: boolean): (rows: AcpmuxRow[], live?: boolean) => AcpmuxRow[] {
  /// Each row as drawn (WeakMap: one result per row object, so an unchanged row keeps its identity
  /// for turnViewFrom and the row memo).
  const shaped = new RowMemo<AcpmuxRow, AcpmuxRow | null>();

  /// The last call's rows and pass, held weakly: the next call's head and output say how much of
  /// them they kept.
  let lastQuiet: { rows: WeakRef<AcpmuxRow[]>; read: WeakRef<PrefixFlat<AcpmuxRow, AcpmuxRow>> } | undefined;

  function quietPiece(row: AcpmuxRow, keepLast: boolean): AcpmuxRow | null {
    if (keepLast) return shapeRow(row, true, hide);
    if (shaped.has(row)) return shaped.get(row)!;
    const next = shapeRow(row, false, hide);
    shaped.set(row, next);
    return next;
  }

  function shapePieces(pieces: readonly AcpmuxRow[], keepLast: boolean): AcpmuxRow[] {
    const out: AcpmuxRow[] = [];
    const lastIndex = pieces.length - 1;
    for (let index = 0; index < pieces.length; index++) {
      const next = quietPiece(pieces[index]!, keepLast && index === lastIndex);
      if (next) out.push(next);
    }
    return out;
  }

  /// One row as drawn: none for a step of quiet thoughts only (any thoughts, with `hide`), and a reply
  /// with reasoning in its text as its thoughts and its words (``inlineThoughtRows``).
  function quietRow(row: AcpmuxRow): readonly AcpmuxRow[] {
    const pieces = inlineThoughtRows(row);
    const keepLast = row.live === true || row.turnEndKept === true;
    if (!pieces) {
      const next = quietPiece(row, keepLast);
      return next ? [next] : EMPTY_THOUGHT_ROWS;
    }
    return shapePieces(pieces, keepLast);
  }

  /// The live last row as drawn: its thought that may still stream stays (``shapeRow`` `keepLast`).
  function liveRows(row: AcpmuxRow): readonly AcpmuxRow[] {
    const pieces = inlineThoughtRows(row);
    if (!pieces) {
      const next = quietPiece(row, true);
      return next ? [next] : EMPTY_THOUGHT_ROWS;
    }
    return shapePieces(pieces, true);
  }

  const quietReads = new PrefixFlatCache<AcpmuxRow, AcpmuxRow>(quietRow);
  /// Each pass's answer, with the last row it was given (a pass with another last row answers again).
  const quietOutputs = new WeakMap<
    PrefixFlat<AcpmuxRow, AcpmuxRow>,
    { split: boolean; last: readonly AcpmuxRow[] | undefined; out: AcpmuxRow[] }
  >();

  return (rows, live = false) => {
    // The pane shapes its rows on every snapshot: the rows before the last are read again only after
    // the last one kept (prefixFlatMap.ts), so a snapshot costs the rows it changed. The last row
    // with `live` keeps its streaming thought and is shaped on its own.
    const split = live && rows.length > 0;
    const previous = lastQuiet?.read.deref();
    const head = split ? rows.slice(0, -1) : rows;
    // The head is a new array each snapshot: it keeps as much of the last head as the rows kept of
    // the last rows (an O(1) answer for the client's snapshots), so the pass below need not walk it.
    const lastRows = lastQuiet?.rows.deref();
    if (split && previous && lastRows) noteKeptPrefix(head, previous.rows, keptPrefix(lastRows, rows));
    const read = quietReads.read(head);
    const last = split ? liveRows(rows.at(-1)!) : undefined;
    lastQuiet = { rows: new WeakRef(rows), read: new WeakRef(read) };
    const kept = quietOutputs.get(read);
    if (kept && kept.split === split && sameRows(kept.last, last)) return kept.out;
    const same = sameUntil(read, previous);
    const changed =
      read.items.length !== head.length ||
      same < head.length ||
      (split && (last!.length !== 1 || last![0] !== rows.at(-1)));
    const out = changed ? (last ? [...read.items, ...last] : [...read.items]) : rows;
    // A copy keeps the last copy's leading items as far as the pass kept them.
    const lastOut = previous && quietOutputs.get(previous)?.out;
    if (changed && lastOut && lastOut !== out)
      noteKeptPrefix(out, lastOut, Math.min(keptPrefix(previous!.items, read.items), previous!.items.length));
    quietOutputs.set(read, { split, last, out });
    return out;
  };
}

/// The transcript's rows with the reasoning a model wrote into its reply's text drawn as thoughts
/// (inlineThoughts.ts), each step's consecutive thoughts merged and its quiet thoughts
/// (isQuietThought) left out; a step that held only quiet thoughts is left out whole. A thought
/// that may still stream stays (the live turn's "Thinking" line reads it): the last of a row the
/// turns mark `live`, or with `live` (the chat is working), the last of the last row. `rows` itself
/// when nothing changes. The Thinking and Verbose levels draw these (chatDetail.ts).
export const withoutQuietThoughts = thoughtShaper(false);

/// As `withoutQuietThoughts`, with every thought left out, not only the quiet ones: the chat's
/// Normal level, the default (chatDetail.ts, https://github.com/manaflow-ai/cmux/issues/66574: "the
/// reasoning stufff still shows up which is annoying"). Only a thought that may still stream stays,
/// for the live line's "Thinking" and its heard clock; it goes once the turn moves past it.
export const withoutThoughts = thoughtShaper(true);

/// One copy per row object, so a kept row keeps its identity from pass to pass.
const turnEndKeptCopies = new WeakMap<AcpmuxRow, AcpmuxRow>();

/// `rows` with the rows in `keep` marked `turnEndKept`: an ended turn's rows draw as its live turn
/// drew them (its thought, its footer's slot) until they are off screen (turnEndKeep.ts), so the end
/// takes nothing out from under the reader. The kept rows are the last turns', near the end: the
/// walk goes back from it.
export function withTurnEndKept(rows: AcpmuxRow[], keep: ReadonlySet<string> | undefined): AcpmuxRow[] {
  if (!keep || keep.size === 0) return rows;
  let out: AcpmuxRow[] | undefined;
  let left = keep.size;
  for (let index = rows.length - 1; index >= 0 && left > 0; index -= 1) {
    const row = rows[index]!;
    if (!keep.has(row.id)) continue;
    left -= 1;
    let copy = turnEndKeptCopies.get(row);
    if (!copy) {
      copy = { ...row, turnEndKept: true };
      turnEndKeptCopies.set(row, copy);
    }
    if (out === undefined) out = rows.slice();
    out[index] = copy;
  }
  return out ?? rows;
}

/// The rows a chat draws by whether its level shows thoughts (chatDetail.ts `detailParts`).
export const shapeThoughts = (rows: AcpmuxRow[], live: boolean, thoughts: boolean): AcpmuxRow[] =>
  (thoughts ? withoutQuietThoughts : withoutThoughts)(rows, live);

/// How many leading items of a pass are its rows' own objects (a row shaping left as it was), read
/// only past what the pass kept of `previous`'s items and rows: a long chat's snapshot compares its
/// changed rows, not every row (bench/transcript-replay.bench.ts, god log).
const sameUntilOf = new WeakMap<PrefixFlat<AcpmuxRow, AcpmuxRow>, number>();
function sameUntil(read: PrefixFlat<AcpmuxRow, AcpmuxRow>, previous?: PrefixFlat<AcpmuxRow, AcpmuxRow>): number {
  const known = sameUntilOf.get(read);
  if (known !== undefined) return known;
  let from = 0;
  const before = previous && previous !== read ? sameUntilOf.get(previous) : undefined;
  if (previous && before !== undefined) {
    // Where both the items and the rows are the last pass's, each pair compares as it did.
    const kept = Math.min(keptPrefix(previous.items, read.items), keptPrefix(previous.rows, read.rows));
    if (before < kept) {
      sameUntilOf.set(read, before);
      return before;
    }
    from = kept;
  }
  const limit = Math.min(read.items.length, read.rows.length);
  while (from < limit && read.items[from] === read.rows[from]) from += 1;
  sameUntilOf.set(read, from);
  return from;
}

function sameRows(a: readonly AcpmuxRow[] | undefined, b: readonly AcpmuxRow[] | undefined): boolean {
  if (a === b) return true;
  if (a === undefined || b === undefined || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/// One part of a thought's text: a heading line as its own title, or the text between headings.
export type ThoughtPart = { title: string } | { text: string };

/// A whole-line heading: Codex's reasoning summaries open each part with `**Heading**`, some models
/// with `# Heading`.
const HEADING = /^\s*(?:#{1,6}\s+(.+?)\s*#*|\*\*([^*]+?)\*\*)\s*$/;
/// An inline bold lead-in on one line (Gemini's `**Analyzing the bug:** Let me check...` or
/// `**Step 1**: ...`): splits into a heading title plus body text with no raw `**` markers.
const INLINE_HEADING = /^\s*\*\*([^*]+?)(?::\*\*\s+|\*\*\s*[:—–-]\s+)(.+)$/;

const TRIM_CHUNK_RE = /^\n+|\s+$/g;

function isHeadingCandidateLine(text: string, start: number, end: number): boolean {
  let p = start;
  while (p < end) {
    const c = text.charCodeAt(p);
    if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) {
      p += 1;
      continue;
    }
    if (c === 35) return true; // #
    if (c === 42) return p + 1 < end && text.charCodeAt(p + 1) === 42; // **
    return c >= 128; // Unicode whitespace could precede # or **
  }
  return false;
}

/// Whether `text` contains a structured heading line (`**Heading**`, `# Heading`, or an inline bold
/// lead-in such as `**Heading:** body`).
export function hasThoughtHeading(text: string): boolean {
  if (!text.includes("#") && !text.includes("**")) return false;
  const len = text.length;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (isHeadingCandidateLine(text, start, end)) {
      const line = text.slice(start, end);
      const heading = HEADING.exec(line);
      if ((heading?.[1] ?? heading?.[2])?.trim()) return true;
      const inline = INLINE_HEADING.exec(line);
      if (inline?.[1]?.trim()) return true;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return false;
}

/// A thought's text in parts: each heading line a title of its own, drawn without its marks (never
/// `**Heading**` in the text, never glued after "Thought"), and the text around it.
export function thoughtParts(text: string): ThoughtPart[] {
  if (!text.includes("#") && !text.includes("**")) {
    const chunk = text.replace(TRIM_CHUNK_RE, "");
    return chunk ? [{ text: chunk }] : [];
  }
  const parts: ThoughtPart[] = [];
  let leadBody: string | undefined;
  let chunkStart = -1;
  let chunkEnd = -1;
  const flush = () => {
    let raw: string;
    if (leadBody !== undefined) {
      raw = chunkStart >= 0 ? `${leadBody}\n${text.slice(chunkStart, chunkEnd)}` : leadBody;
      leadBody = undefined;
    } else if (chunkStart >= 0) {
      raw = text.slice(chunkStart, chunkEnd);
    } else {
      return;
    }
    chunkStart = -1;
    chunkEnd = -1;
    const chunk = raw.replace(TRIM_CHUNK_RE, "");
    if (chunk) parts.push({ text: chunk });
  };
  const len = text.length;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (isHeadingCandidateLine(text, start, end)) {
      const line = text.slice(start, end);
      const heading = HEADING.exec(line);
      const title = (heading?.[1] ?? heading?.[2])?.trim();
      if (title) {
        flush();
        parts.push({ title });
        if (nl < 0) break;
        start = nl + 1;
        continue;
      }
      const inline = INLINE_HEADING.exec(line);
      const inlineTitle = inline?.[1]?.trim();
      if (inlineTitle) {
        flush();
        parts.push({ title: inlineTitle });
        const body = inline?.[2]?.trim();
        if (body) leadBody = body;
        if (nl < 0) break;
        start = nl + 1;
        continue;
      }
    }
    if (chunkStart < 0) chunkStart = start;
    chunkEnd = end;
    if (nl < 0) break;
    start = nl + 1;
  }
  flush();
  return parts;
}

/// A thought's text as it draws: its headings without their marks, for Find's count.
export function drawnThought(text: string): string {
  const parts = thoughtParts(text);
  let out = "";
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]!;
    const segment = "title" in part ? part.title : part.text;
    out = i === 0 ? segment : `${out}\n${segment}`;
  }
  return out;
}

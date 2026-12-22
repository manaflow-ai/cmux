// A running command's newer output as its own store, by call id: what streamingRow.ts is for a
// streamed reply's text (Leo, 2026-11-04: "It should just never, ever ... be [freaking] acceptable
// for there to be some sort of linear time growth degradation"). Through the pane's snapshot, each
// output update rendered the pane, header and Session Info once (bench/delta-renders.bench.ts: 1.02,
// 1.02, 1.05 renders per update at 50 to 5,000 rows), though none draws a running call's output.
//
// When a snapshot differs from the last only in one shell call's output growing (`toolOutputOnly`),
// and the new text names nothing the pane reads from output (a link, a `#N`, a repository: header
// Preview, Session Info's pull requests, bare `#N` scopes), the pane keeps its snapshot and the
// output goes here. The row that draws the call reads it (`useLiveToolRow`) and renders alone. Any
// other change goes through the pane (`redraw`); once that commits, earlier entries go (`settle`).
// One entry per call updated since the pane drew.
import { useMemo, useSyncExternalStore } from "react";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "./model";
import { outputShapesRows } from "./conversation/toolGroups";
import { stripAnsi } from "./conversation/toolOutputModel";
import { oneRowChangeFrom } from "./rowChanges";
import { settledRead, whenSettled } from "./paneSettle";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// A call's output now (`output`) and in the rows the pane drew (`drawn`): a row whose call still
/// has that output takes the newer one. `epoch`: the pane's draws asked for before it (`redraw`).
/// `ahead`: updates held since `drawn`; the row's version advances by it so memoized row renderers
/// draw each update (direct.ts: +1 per update).
type Entry = {
  readonly output: string;
  readonly drawn: string | undefined;
  readonly ahead: number;
  readonly seq: number;
  readonly epoch: number;
};

const entries = new Map<string, Entry>();
const listeners = new Map<string, Set<() => void>>();
/// Hear every call's update (transcript/drawnNow.ts).
const anyListeners = new Set<() => void>();
let seq = 0;
let epoch = 0;

function notify(id: string): void {
  whenSettled(`tool:${id}`, () => {
    const set = listeners.get(id);
    if (set) for (const listener of set) listener();
    for (const listener of anyListeners) listener();
  });
}

export const liveToolOutput = {
  /// Call `id`'s output moved to `output` without the pane; `before` is its output in the previous
  /// snapshot. Notifies only rows drawing that call.
  set(id: string, output: string, before: string | undefined): void {
    const kept = entries.get(id);
    const same = kept !== undefined && kept.epoch === epoch;
    const drawn = same ? kept.drawn : before;
    entries.set(id, { output, drawn, ahead: same ? kept.ahead + 1 : 1, seq: (seq += 1), epoch });
    notify(id);
  },
  get: (id: string): Entry | undefined => entries.get(id),
  /// `listener` hears any call's output move without the pane.
  subscribe(listener: () => void): () => void {
    anyListeners.add(listener);
    return () => void anyListeners.delete(listener);
  },
  /// The pane is drawing a newer snapshot; later updates are told from its rows. Earlier entries stay
  /// until it commits, for rows drawn from older rows meanwhile.
  redraw(): number {
    return (epoch += 1);
  },
  /// The pane committed draw `drawnEpoch`: its rows hold each call's output as of then, so earlier
  /// entries go. Silent: such a row already redrew in that commit and no longer has the entry's
  /// `drawn` output (`useLiveToolRow`).
  settle(drawnEpoch: number): void {
    for (const [id, entry] of entries) if (entry.epoch < drawnEpoch) entries.delete(id);
  },
  /// How many calls hold an entry (tests).
  get size(): number {
    return entries.size;
  },
};

function subscribe(ids: readonly string[], listener: () => void): () => void {
  for (const id of ids) {
    let set = listeners.get(id);
    if (!set) listeners.set(id, (set = new Set()));
    set.add(listener);
  }
  return () => {
    for (const id of ids) {
      const set = listeners.get(id);
      if (!set) continue;
      set.delete(listener);
      if (set.size === 0) listeners.delete(id);
    }
  };
}

/// The calls a row draws (its activity items' tools), one list per row object.
const callIds = new WeakMap<AcpmuxRow, readonly string[]>();
const NO_IDS: readonly string[] = [];

function idsOf(row: AcpmuxRow): readonly string[] {
  if (!row.items?.length) return NO_IDS;
  let ids = callIds.get(row);
  if (!ids) {
    const found: string[] = [];
    for (const item of row.items) if (item.tool?.id && item.tool.status === "in_progress") found.push(item.tool.id);
    ids = found.length ? found : NO_IDS;
    callIds.set(row, ids);
  }
  return ids;
}

const noSubscribe = (): (() => void) => () => {};
const zero = (): number => 0;

/// The row as drawn now: `row`, with each running call whose output moved without the pane holding
/// its newer output. Only the live transcript (`active`) subscribes, each row only to its own
/// running calls, so an update renders one row: O(1) in transcript length.
export function useLiveToolRow(row: AcpmuxRow, active: boolean): AcpmuxRow {
  const ids = active ? idsOf(row) : NO_IDS;
  const items = row.items;
  const listen = useMemo(() => (ids.length ? (listener: () => void) => subscribe(ids, listener) : noSubscribe), [ids]);
  // The newest entry's number among the row's calls; changes with each update.
  const read = useMemo(
    () =>
      ids.length
        ? settledRead(() => {
            // An entry counts only while the row holds the output it moved on from.
            let newest = 0;
            for (const item of items!) {
              const entry = item.tool ? entries.get(item.tool.id) : undefined;
              if (entry && entry.drawn === item.tool!.output) newest = Math.max(newest, entry.seq);
            }
            return newest;
          })
        : zero,
    [ids, items],
  );
  const version = useSyncExternalStore(listen, read, zero);
  return useMemo(() => (version === 0 ? row : withLiveOutput(row)), [row, version]);
}

/// `rows` as drawn now, each with live output applied (`withLiveOutput`); the same array when none.
/// For readers at a person's action, not each update: keyboard copy of a row or range, and Find on
/// open (review of #37907). O(rows) per call, only while an entry is held; untouched rows stay the
/// same objects, so Find's per-row caches hold.
export function rowsWithLiveOutput(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  if (entries.size === 0) return rows;
  let next: AcpmuxRow[] | undefined;
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (!row.items?.length) continue;
    const live = withLiveOutput(row);
    if (live === row) continue;
    next ??= rows.slice();
    next[index] = live;
  }
  return next ?? rows;
}

/// `row` with each call's newer output (`liveToolOutput`), the same row when none has one.
export function withLiveOutput(row: AcpmuxRow): AcpmuxRow {
  if (entries.size === 0) return row;
  let ahead = 0;
  const previous = row.items ?? [];
  let items: AcpmuxActivity[] | undefined;
  for (let index = 0; index < previous.length; index++) {
    const item = previous[index]!;
    const tool = item.tool;
    const entry = tool ? entries.get(tool.id) : undefined;
    if (!tool || !entry || entry.drawn !== tool.output) continue;
    ahead += entry.ahead;
    // Copy only when a held output actually matches the row's drawn output.
    items ??= previous.slice();
    items[index] = { ...item, tool: { ...tool, output: entry.output } };
  }
  return items && ahead ? { ...row, items, version: row.version + ahead } : row;
}

/// What new output may name that the pane reads: a link (`://`: header Preview, Session Info's pull
/// requests), a `#N`, a GitHub address or a `-R`/`--repo` flag (bare `#N` scopes,
/// conversation/bareReferences.ts). Such text goes through the pane.
const NAMES_SOMETHING = /:\/\/|#|github\.com|-R|--repo/;
/// The earlier output's end is read with the new text, so a name split across updates is seen.
const OVERLAP = 16;

/// A running call's output end, for its next update (`namesSomething`): raw length and last chars
/// read (`end`, `raw`), an unfinished escape sequence (`carry`), the last OVERLAP chars without
/// escapes (`text`), and whether the last word names something (`open`): a link or `#N` still being
/// printed, which more text without a leading space changes (`http://localhost:\x1b[1m` then
/// `5173`, `/ad` then `min`; review of #37907), however long ago it started.
type Tail = {
  readonly end: number;
  readonly raw: string;
  readonly carry: string;
  readonly text: string;
  readonly open: boolean;
};
/// By call id, newest last; a call's entry goes when it stops running, and past the cap the oldest.
const tails = new Map<string, Tail>();
const TAILS_CAP = 64;
/// How far back from the end a call's last word is looked for, on first read.
const LAST_WORD_SCAN = 4096;
/// An escape sequence that has not ended yet, at the end of the text; longer than CARRY_CAP, text.
// eslint-disable-next-line no-control-regex
const UNFINISHED_ESCAPE = /\x1b(?:\[[0-?]*[ -/]*|\][^\x07\x1b]*|[()*+])?$/;
const CARRY_CAP = 256;

const isSpace = (code: number): boolean =>
  code === 32 || (code >= 9 && code <= 13) || code === 0xa0 || code === 0x2028 || code === 0x2029 || code === 0xfeff;

function lastSpace(text: string, from = text.length, stop = 0): number {
  for (let at = from - 1; at >= stop; at -= 1) if (isSpace(text.charCodeAt(at))) return at;
  return -1;
}

/// `tail` read on with `chunk`: whether the new text may name something the pane reads, plus the
/// new end. O(chunk).
function readOn(tail: Tail, chunk: string): { names: boolean; next: Tail } {
  const rawText = tail.carry + chunk;
  const unfinished = UNFINISHED_ESCAPE.exec(rawText);
  const cut = unfinished && rawText.length - unfinished.index <= CARRY_CAP ? unfinished.index : rawText.length;
  const plain = stripAnsi(rawText.slice(0, cut));
  const scanned = tail.text + plain;
  // A space first ends the open word; any other text (or none yet) may change it.
  const continues = !(plain.length > 0 && isSpace(plain.charCodeAt(0)));
  const names = (tail.open && continues) || NAMES_SOMETHING.test(scanned);
  const space = lastSpace(plain);
  const open =
    space >= 0
      ? NAMES_SOMETHING.test(plain.slice(space + 1))
      : tail.open || NAMES_SOMETHING.test(tail.text.slice(lastSpace(tail.text) + 1) + plain);
  const end = tail.end + chunk.length;
  const raw = (tail.raw + chunk).slice(-OVERLAP);
  return { names, next: { end, raw, carry: rawText.slice(cut), text: scanned.slice(-OVERLAP), open } };
}

/// Call `id`'s output end as of `old`: the kept one if read to there, else re-read from its last
/// word (O(that word), up to LAST_WORD_SCAN; a longer one counts as open).
function tailOf(id: string, old: string): Tail {
  const kept = tails.get(id);
  if (kept && kept.end === old.length && old.endsWith(kept.raw)) return kept;
  const stop = Math.max(0, old.length - LAST_WORD_SCAN);
  const space = lastSpace(old, old.length, stop);
  const from = space >= 0 ? Math.max(0, space - OVERLAP) : stop;
  const start: Tail = { end: from, raw: "", carry: "", text: "", open: space < 0 && from > 0 };
  return readOn(start, old.slice(from)).next;
}

/// Whether `output`, grown from `old`, may name something new the pane reads; keeps call `id`'s
/// end for its next update.
function namesSomething(id: string, old: string, output: string): boolean {
  // The raw text too: a hyperlink's address is inside its escape sequence.
  const rawNames = NAMES_SOMETHING.test(output.slice(Math.max(0, old.length - OVERLAP)));
  const { names, next } = readOn(tailOf(id, old), output.slice(old.length));
  tails.delete(id);
  tails.set(id, next);
  if (tails.size > TAILS_CAP) tails.delete(tails.keys().next().value!);
  return rawNames || names;
}

/// The call whose output alone moved from `previous` to `next`, with its output before and now, else
/// undefined. The client says which row changed (`markOneRowChange`), so only that row is read:
/// O(1) in transcript length, O(its items) plus the new text.
export function toolOutputOnly(
  previous: AcpmuxSnapshot,
  next: AcpmuxSnapshot,
): { id: string; output: string; before: string | undefined } | undefined {
  const index = oneRowChangeFrom(next.rows, previous.rows);
  if (index === undefined || !sameButRows(previous, next)) return undefined;
  return toolRowOutputGrew(previous.rows[index], next.rows[index]);
}

/// `toolOutputOnly` for one row: the call whose output alone moved from row `before` to `after`,
/// else undefined. Also for snapshots that moved the streaming reply too (streamedOnly.ts
/// `streamedWithToolOutput`).
export function toolRowOutputGrew(
  before: AcpmuxRow | undefined,
  after: AcpmuxRow | undefined,
): { id: string; output: string; before: string | undefined } | undefined {
  if (!before || !after || before.id !== after.id || after.kind !== "activity") return undefined;
  if (!sameExcept(before, after, ROW_KEYS)) return undefined;
  const was = before.items;
  const now = after.items;
  if (!was || !now || was.length !== now.length) return undefined;
  let changed: { from: Tool; to: Tool; item: AcpmuxActivity } | undefined;
  for (let index = 0; index < now.length; index += 1) {
    const a = was[index]!;
    const b = now[index]!;
    if (a === b) continue;
    if (changed || !a.tool || !b.tool || !sameExcept(a, b, ITEM_KEYS)) return undefined;
    changed = { from: a.tool, to: b.tool, item: b };
  }
  if (!changed) return undefined;
  const { from, to, item } = changed;
  if (to.status !== "in_progress") tails.delete(to.id);
  if (to.kind !== "execute" || to.status !== "in_progress" || from.id !== to.id) return undefined;
  if (!sameExcept(from, to, TOOL_KEYS)) return undefined;
  // A call's first output makes it more than a draft (toolGroups.ts `isDraftCall`); output of a send,
  // a who-else question or a dispatch is read into rows of its own (`outputShapesRows`). Both shape
  // the pane's rows.
  if (!from.output) return undefined;
  if (shapesRows(item, to)) return undefined;
  const old = from.output;
  const output = to.output;
  if (typeof output !== "string" || output.length <= old.length || !output.startsWith(old)) return undefined;
  if (namesSomething(to.id, old, output)) return undefined;
  return { id: to.id, output, before: from.output };
}

const JSON_START = /^\s*[[{]/;

/// Whether the row readers (toolGroups.ts `outputShapesRows`) make rows from this running shell
/// call. They decide from command, title and input, which output updates leave alone (`TOOL_KEYS`),
/// except that a dispatch card also takes its kind from JSON output (`{"event":{"kind":…}}`). So the
/// readers run once per call without output (`staticShapes`), and again per update only when output
/// is JSON. Ordinary output costs a lookup and one regex per update.
function shapesRows(item: AcpmuxActivity, tool: Tool): boolean {
  if (staticShapes(item, tool)) return true;
  return JSON_START.test(tool.output ?? "") && outputShapesRows(item);
}

type ShapesMemo = {
  readonly command: string | undefined;
  readonly title: string;
  readonly inputSummary: string | undefined;
  readonly shapes: boolean;
};
/// Running calls' readings by call id, newest last. Few run at once; past the cap the oldest goes,
/// costing one more reader run if read again.
const shapesMemo = new Map<string, ShapesMemo>();
const SHAPES_MEMO_CAP = 64;

function staticShapes(item: AcpmuxActivity, tool: Tool): boolean {
  const kept = shapesMemo.get(tool.id);
  if (kept && kept.command === tool.command && kept.title === tool.title && kept.inputSummary === tool.inputSummary)
    return kept.shapes;
  // Without output: what the readers make of the call whatever it prints.
  const shapes = outputShapesRows({ ...item, tool: { ...tool, output: undefined } });
  shapesMemo.delete(tool.id);
  shapesMemo.set(tool.id, { command: tool.command, title: tool.title, inputSummary: tool.inputSummary, shapes });
  if (shapesMemo.size > SHAPES_MEMO_CAP) shapesMemo.delete(shapesMemo.keys().next().value!);
  return shapes;
}
const ROW_KEYS = new Set(["version", "items"]);
const ITEM_KEYS = new Set(["tool"]);
const TOOL_KEYS = new Set(["output"]);

/// Every own field of the two objects is the same, except those in `except` (maybe absent on one
/// side).
function sameExcept(previous: object, next: object, except: ReadonlySet<string>): boolean {
  const before = previous as Record<string, unknown>;
  const after = next as Record<string, unknown>;
  let count = 0;
  for (const key in after) {
    if (except.has(key)) continue;
    count += 1;
    if (!Object.is(before[key], after[key])) return false;
  }
  for (const key in before) if (!except.has(key)) count -= 1;
  return count === 0;
}

/// Single-word record kinds a live record can name in `connection` (direct.ts
/// `emitInFrame(event.kind)`); other kinds are `snake_case` or dotted (`claude.system.task_progress`).
/// Link states and client reasons ("connected", "attached", "failed", "session changed",
/// "waiting: daemon") are neither, so each stays its own value.
const WORD_RECORD_KINDS: ReadonlySet<string> = new Set(["status", "response", "mode", "plan", "titled", "tools"]);
const RECORD_KIND = /^[a-z][a-z0-9]*(?:[._][a-z0-9]+)+$/;

/// Whether `connection` names the live record kind that moved the snapshot, not a link state.
export function recordReason(connection: unknown): boolean {
  return typeof connection === "string" && (RECORD_KIND.test(connection) || WORD_RECORD_KINDS.has(connection));
}

/// Whether two `connection` values draw the same: equal, or both a live record's kind. That kind is
/// why the client emitted, and nothing drawn reads it (model.ts `linkUp`). Before, a subagent's
/// progress, task note or status record between thought chunks read as a change, so the next chunk
/// fell through every row-local bypass to a whole-pane draw.
export function sameLink(before: unknown, after: unknown): boolean {
  return Object.is(before, after) || (recordReason(before) && recordReason(after));
}

/// Every field of the two snapshots is the same object, except `rows`.
export function sameButRows(drawn: AcpmuxSnapshot, next: AcpmuxSnapshot): boolean {
  const before = drawn as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  const keys = Object.keys(after);
  if (keys.length !== Object.keys(before).length) return false;
  for (const key of keys) {
    if (key === "rows") continue;
    if (Object.is(before[key], after[key])) continue;
    // `direct.ts` projects this metadata anew on every snapshot, but `lastSeq` and `forkSeqs` stay
    // the same. Treat the value-equivalent wrapper as unchanged so row-local streams stay fast.
    if (key === "settled" && sameSettled(before[key], after[key])) continue;
    // `connection` is why the client emitted: the link state, or the kind of the record that moved a
    // row (`sameLink`).
    if (key === "connection" && sameLink(before[key], after[key])) continue;
    return false;
  }
  return true;
}

function sameSettled(before: unknown, after: unknown): boolean {
  if (!before || !after || typeof before !== "object" || typeof after !== "object") return false;
  const left = before as { lastSeq?: unknown; forkSeqs?: unknown };
  const right = after as { lastSeq?: unknown; forkSeqs?: unknown };
  if (left.lastSeq !== right.lastSeq || left.forkSeqs === right.forkSeqs) return left.lastSeq === right.lastSeq;
  const leftSeqs = left.forkSeqs;
  const rightSeqs = right.forkSeqs;
  if (!Array.isArray(leftSeqs) || !Array.isArray(rightSeqs)) return false;
  return leftSeqs.length === rightSeqs.length && leftSeqs.every((value, index) => value === rightSeqs[index]);
}

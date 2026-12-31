// A streaming thought's newer text as its own store, by row id: what streamingRow.ts is for a reply's
// text and liveToolOutput.ts for a running command's output, for the thought an activity row ends
// with (Leo, 2026-11-16: "the dream is infinite chats of infinite length with flat or no growth in
// cpu/memory/even disk"). Drawn through the pane's snapshot, each thought chunk rendered the pane
// root, its header, the composer and Session Info (bench/delta-renders.bench.ts `thought`), though
// none of them draws a thought.
//
// When the client's newest snapshot differs from the one before it only in one activity row's last
// thought growing (`thoughtOnly`), and the transcript draws that thought as the client holds it
// (`drewThoughts`), the pane keeps its snapshot and the newer thought goes here. The row that draws
// it reads it (`useLiveThoughtRow`) and renders alone. Any other change goes through the pane
// (`redraw`), and once that commits the entries made before it go (`settle`).
import { useCallback, useMemo, useSyncExternalStore } from "react";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "./model";
import { isThought, isQuietThought } from "./conversation/thoughts";
import { settledRead, whenSettled } from "./paneSettle";
import { oneRowChangeFrom } from "./rowChanges";
import { rowsWithLiveOutput, sameButRows } from "./liveToolOutput";
import { rowsWithStreamingRow } from "./streamingRow";
import { drewRunningTurn, hiddenUnderFold, drewEmptyFold } from "./drawnRows";
import { lineCalledNow } from "./liveCallLine";
import { heldAsRead } from "./conversation/turns";

/// A row's thought now (`to`), and the thought item the pane's rows drew (`from`): a drawn row whose
/// last item is still `from` draws `to`. `ahead`: the chunks since `from`, which the row's version
/// moves on by, so a renderer that memoizes on the version draws each one.
type Entry = {
  readonly from: AcpmuxActivity;
  readonly to: AcpmuxActivity;
  readonly ahead: number;
  readonly seq: number;
  readonly epoch: number;
};

const entries = new Map<string, Entry>();
const listeners = new Map<string, Set<() => void>>();
let seq = 0;
let epoch = 0;
/// Thought chunks drawn without the pane since it last drew, and who hears them: the live line,
/// whose "Waiting" clock counts from the turn's last event (`liveThoughtHeard`).
let heard = 0;
const lineListeners = new Set<() => void>();

export const liveThought = {
  /// Row `id`'s last thought moved on from `before` to `after` without the pane. Notifies the row
  /// that draws it, and the live line, which hears the turn go on.
  set(id: string, before: AcpmuxActivity, after: AcpmuxActivity): void {
    const kept = entries.get(id);
    const same = kept !== undefined && kept.epoch === epoch && kept.to === before;
    entries.set(id, {
      from: same ? kept.from : before,
      to: after,
      ahead: same ? kept.ahead + 1 : 1,
      seq: (seq += 1),
      epoch,
    });
    heard += 1;
    whenSettled(`thought:${id}`, () => {
      const set = listeners.get(id);
      if (set) for (const listener of set) listener();
    });
    whenSettled("thought-line", () => {
      for (const listener of lineListeners) listener();
    });
  },
  get: (id: string): Entry | undefined => entries.get(id),
  /// The pane is drawing a newer snapshot: a later chunk is told from that snapshot's rows.
  redraw(): number {
    heard = 0;
    return (epoch += 1);
  },
  /// The pane committed the snapshot of draw `drawnEpoch`: the entries made before it go. Silent:
  /// the rows it drew hold those thoughts.
  settle(drawnEpoch: number): void {
    for (const [id, entry] of entries) if (entry.epoch < drawnEpoch) entries.delete(id);
  },
  /// How many rows hold an entry (tests).
  get size(): number {
    return entries.size;
  },
};

/// The thought item each live-turn row of the transcript drew last, by row id (`drewThoughts`).
let drawn = new Map<string, AcpmuxActivity>();
/// The live-turn activity rows that transcript draw drew ending with no thought (`quietLeftOut`).
let drawnBare = new Set<string>();
/// The rows of that draw, for `thoughtMiss` (debug) to say what the transcript drew in that row's place.
let drawnRowsSeen: readonly AcpmuxRow[] | undefined;
/// What the transcript drew of the running turn: each row's last item when it is a thought. Read
/// from the end back to the turn's prompt, so O(the running turn's rows), not the chat's.
export function drewThoughts(rows: readonly AcpmuxRow[] | undefined): void {
  const next = new Map<string, AcpmuxActivity>();
  const bare = new Set<string>();
  drewRunningTurn(rows);
  if (rows)
    for (let index = rows.length - 1; index >= 0; index -= 1) {
      const row = rows[index]!;
      if (row.kind === "user") break;
      const last = row.kind === "activity" ? row.items?.at(-1) : undefined;
      if (last && isThought(last)) next.set(row.id, last);
      else if (row.kind === "activity") bare.add(row.id);
    }
  drawn = next;
  drawnBare = bare;
  drawnRowsSeen = rows;
}

/// Whether the pane's chat draws no thoughts (its level, chatDetail.ts `showsThoughts`: Normal, the
/// default). Then the rows the transcript gets hold none (thoughts.ts `withoutThoughts`), save the
/// last of a row that may still stream (`keepsStreamingThought`).
let thoughtsHidden = false;
/// The pane shaped its rows at a level that draws thoughts (`shows`) or none (App.tsx `chatThoughts`).
export function paneShowsThoughts(shows: boolean): void {
  thoughtsHidden = !shows;
}

/// Whether thoughts.ts `withoutThoughts` may keep `row`'s last thought: the last of a row the turns
/// mark `live`, or of the chat's last row while it works (App.tsx `rowsWorking`). Which row is last
/// there is after the pane's own filters (permissions, recaps), so while the chat works any row may be.
function keepsStreamingThought(snapshot: AcpmuxSnapshot, row: AcpmuxRow): boolean {
  return row.live === true || snapshot.isWorking || snapshot.tailMidTurn === true;
}

const ROW_KEYS = new Set(["version", "items"]);
const ITEM_KEYS = new Set(["text", "endedAt"]);

function sameThought(previous: AcpmuxActivity | undefined, next: AcpmuxActivity | undefined): boolean {
  return (
    previous !== undefined &&
    next !== undefined &&
    previous.text === next.text &&
    previous.endedAt === next.endedAt &&
    sameExcept(previous, next, ITEM_KEYS)
  );
}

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

/// The row whose last thought alone grew from `previous` to `next`, with that thought before and
/// now, else undefined. The client tells which row changed (rowChanges.ts), so this reads that row
/// alone: O(its items). Only a thought the transcript draws as the client holds it (`drewThoughts`)
/// and that already draws (not quiet: a thought's text and time only grow, so it stays drawn).
///
/// `pending`: the rows of the pane's draw still pending (paneSnapshotLane.ts `PendingPaneDraw`). The
/// transcript on screen is older than them, so its thought's text is not `before`'s; the chunk still
/// goes to the row when the row already draws the thought and the pending draw draws the thought
/// this chunk's run started from (`withLiveThought` reads the entry over that very item, once the
/// draw commits). Before, every chunk while a draw was pending drew the whole pane, and each such
/// draw restarted the pending one, which under load kept it pending: 347 of 969 pane renders a replay
/// window under load (bench replay-under-load RENDERS=1, `miss:…thought…|pending`; goal renderer-main-busy).
export function thoughtOnly(
  previous: AcpmuxSnapshot,
  next: AcpmuxSnapshot,
  pending?: readonly AcpmuxRow[],
): { id: string; before: AcpmuxActivity; after: AcpmuxActivity } | undefined {
  const index = oneRowChangeFrom(next.rows, previous.rows);
  if (index === undefined || !sameButRows(previous, next)) return undefined;
  const row = previous.rows[index];
  const now = next.rows[index];
  if (!row || !now || row.id !== now.id || now.kind !== "activity" || now.streaming !== true) return undefined;
  if (!sameExcept(row, now, ROW_KEYS)) return undefined;
  const was = row.items;
  const items = now.items;
  if (!was || !items || was.length !== items.length || !items.length) return undefined;
  const last = items.length - 1;
  for (let at = 0; at < last; at += 1) if (was[at] !== items[at]) return undefined;
  const before = was[last]!;
  const after = items[last]!;
  if (!isThought(before) || !isThought(after) || before.tool || after.tool) return undefined;
  if (!sameExcept(before, after, ITEM_KEYS) || !after.text.startsWith(before.text)) return undefined;
  // A short thought is quiet once it is finished, but the live transcript deliberately keeps
  // the current thought visible while it streams. `drewThoughts` proves that this row is the one
  // currently drawing it, so its chunks can stay on the row without redrawing the pane.
  const drawnNow = drawnThought(now.id);
  // Under a closed "Working for" that had nothing to open, the chunk that takes a thought out of the
  // quiet rule gives it work to open (turns.ts `liveFoldHidesWork`): the pane draws, so the header
  // shows its chevron. Only that chunk: the ones after it found the fold still marked empty and drew
  // the whole pane each (119 pane renders for a 111-chunk thought, agent-pane-stream-renders). Not
  // one the open read found (turns.ts `heldAsRead`): the running turn leaves it out until it ends, so
  // it gives the fold nothing, and each of its chunks drew the whole pane (about one a chunk).
  if (drawnNow === undefined && hiddenUnderFold(next.rows, index, previous.rows)) {
    if (drewEmptyFold() && isQuietThought(before) && !isQuietThought(after) && !heldAsRead(now, last)) return undefined;
    return { id: now.id, before, after };
  }
  // A thought the open read found draws nothing while its turn runs, its fold open or shut: the
  // running turn leaves it out (turns.ts `withoutReadWork`), however it grows. With the fold open
  // each of its chunks still drew the whole pane: 581 of 1328 pane renders a replay window under load
  // (bench replay-under-load RENDERS=1 on a fleet Mac, `thought:notdrawn`; goal renderer-main-busy).
  if (drawnNow === undefined && heldAsRead(now, last)) return { id: now.id, before, after };
  // A quiet thought (thoughts.ts `isQuietThought`) at the end of a running row: the live transcript
  // draws the row without it (turns.ts `codexRuns`) until it is no longer quiet, so a chunk that keeps
  // it quiet changes nothing drawn but the live line, which hears it (`liveThoughtHeard`). Each such
  // chunk drew the whole pane: 490 of 1188 pane renders a replay window under load (bench
  // replay-under-load RENDERS=1 on a fleet Mac, `thought:notdrawn(activity:tool:…)`; goal
  // renderer-main-busy). The chunk that makes it no longer quiet draws the pane, which draws it.
  if (drawnNow === undefined && quietLeftOut(now.id, before, after)) return { id: now.id, before, after };
  // At a level that draws no thoughts (Normal, the default), a thought the pane's rows leave out
  // (thoughts.ts `withoutThoughts`: any but the last of a row that may still stream) draws nothing
  // however it grows, and this record changes neither the row's `live` nor the chat's working state
  // (`sameButRows`). Each such chunk drew the whole pane: 517 of 1149 pane renders a replay window
  // under load, a self-run turn's thoughts after the prompt's turn ended (bench replay-under-load
  // RENDERS=1 on the fleet Linux pool, `thought:notdrawn(activity:tool:execute…)`; goal
  // visible-frame-p95-under-load).
  if (drawnNow === undefined && thoughtsHidden && !keepsStreamingThought(next, now))
    return { id: now.id, before, after };
  if (pending) {
    if (drawnNow === undefined) return undefined;
    const kept = entries.get(now.id);
    const from = kept && kept.epoch === epoch && kept.to === before ? kept.from : before;
    const drawsFrom = pending.find((pendingRow) => pendingRow.id === now.id);
    if (drawsFrom?.kind !== "activity" || drawsFrom.items?.at(-1) !== from) return undefined;
    return { id: now.id, before, after };
  }
  if (!sameThought(drawnNow, before)) return undefined;
  return { id: now.id, before, after };
}

/// Whether the transcript drew row `id` ending with no thought while its last thought was quiet
/// (`before`) and stays quiet (`after`): it draws the same row either way.
function quietLeftOut(id: string, before: AcpmuxActivity, after: AcpmuxActivity): boolean {
  return drawnBare.has(id) && isQuietThought(before) && isQuietThought(after);
}

/// Debug (replay bench RENDERS=1): the check `thoughtOnly` failed on, for a record that moved a thought.
export function thoughtMiss(previous: AcpmuxSnapshot, next: AcpmuxSnapshot): string {
  const index = oneRowChangeFrom(next.rows, previous.rows);
  if (index === undefined) return "multi";
  if (!sameButRows(previous, next)) return "notrows";
  const row = previous.rows[index];
  const now = next.rows[index];
  if (!row || !now || row.id !== now.id || now.kind !== "activity") return "row";
  if (now.streaming !== true) return `streaming=${String(now.streaming)}`;
  if (!sameExcept(row, now, ROW_KEYS)) {
    const keys = Object.keys(now).filter((k) => !ROW_KEYS.has(k) && !Object.is((row as any)[k], (now as any)[k]));
    return `rowkeys=${keys.join("+")}`;
  }
  const was = row.items ?? [];
  const items = now.items ?? [];
  if (was.length !== items.length) return `len${was.length}->${items.length}`;
  const last = items.length - 1;
  for (let at = 0; at < last; at += 1) if (was[at] !== items[at]) return `notlast(${at}/${last})`;
  const before = was[last]!;
  const after = items[last]!;
  if (!isThought(before) || !isThought(after) || before.tool || after.tool) return "lastnotthought";
  if (!sameExcept(before, after, ITEM_KEYS)) {
    const keys = Object.keys(after).filter(
      (k) => !ITEM_KEYS.has(k) && !Object.is((before as any)[k], (after as any)[k]),
    );
    return `itemkeys=${keys.join("+")}`;
  }
  if (!after.text.startsWith(before.text)) return "notprefix";
  const drawnNow = drawnThought(now.id);
  if (drawnNow === undefined)
    return hiddenUnderFold(next.rows, index, previous.rows)
      ? "hit-hidden"
      : `notdrawn(${drewInPlace(now.id, next.rows.length - 1 - index)})`;
  if (drawnNow.text !== before.text) return `drawntext(${drawnNow.text.length}/${before.text.length})`;
  if (drawnNow.endedAt !== before.endedAt) return "drawnend";
  return sameThought(drawnNow, before) ? "hit" : "drawnkeys";
}

/// Debug: what the transcript's last draw held for row `id` (absent, or its kind and last item's),
/// and how many snapshot rows follow it (`after`).
function drewInPlace(id: string, after: number): string {
  const rows = drawnRowsSeen;
  const at = rows ? rows.findIndex((row) => row.id === id) : -1;
  if (!rows || at < 0) return `absent|after=${after}|drawn=${rows?.length ?? -1}`;
  const row = rows[at]!;
  const last = row.items?.at(-1);
  const lastKind =
    last === undefined ? "none" : isThought(last) ? "thought" : last.tool ? `tool:${last.tool.kind}` : "item";
  return `${row.kind}:${lastKind}|after=${after}|drawnAfter=${rows.length - 1 - at}`;
}

/// The thought the transcript drew for row `id`: the one in its rows, or the newer one this store
/// gave that row since (a chunk after a chunk).
function drawnThought(id: string): AcpmuxActivity | undefined {
  const shown = drawn.get(id);
  const entry = entries.get(id);
  return entry && entry.epoch === epoch && sameThought(entry.from, shown) ? entry.to : shown;
}

function subscribe(id: string, listener: () => void): () => void {
  let set = listeners.get(id);
  if (!set) listeners.set(id, (set = new Set()));
  set.add(listener);
  return () => {
    set.delete(listener);
    if (set.size === 0) listeners.delete(id);
  };
}

const noSubscribe = (): (() => void) => () => {};
const zero = (): number => 0;

/// `row` with its last thought as it is now: the store's newer thought while the row's last item is
/// the one the entry moved on from.
function withLiveThought(row: AcpmuxRow): AcpmuxRow {
  const entry = entries.get(row.id);
  const items = row.items;
  if (!entry || !items?.length || items[items.length - 1] !== entry.from) return row;
  return { ...row, items: [...items.slice(0, -1), entry.to], version: row.version + entry.ahead };
}

/// The row as the transcript draws it now. Only the pane's live transcript (`active`) subscribes,
/// and only a row that ends with a thought, so a chunk renders the one row that draws it.
export function useLiveThoughtRow(row: AcpmuxRow, active: boolean): AcpmuxRow {
  const last = row.kind === "activity" ? row.items?.at(-1) : undefined;
  const listens = active && last !== undefined && isThought(last);
  const id = row.id;
  const listen = useCallback(
    (listener: () => void) => (listens ? subscribe(id, listener) : noSubscribe()),
    [listens, id],
  );
  const read = useMemo(
    () =>
      settledRead(() => {
        const entry = listens ? entries.get(id) : undefined;
        return entry && entry.from === last ? entry.seq : 0;
      }),
    [listens, id, last],
  );
  const version = useSyncExternalStore(listens ? listen : noSubscribe, listens ? read : zero, zero);
  return useMemo(() => (version === 0 ? row : withLiveThought(row)), [row, version]);
}

/// `rows` with each row's newer thought (`withLiveThought`), the same array when none has one. For
/// what reads the rows at a person's action (copy), not per chunk.
export function rowsWithLiveThoughts(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  if (entries.size === 0) return rows;
  let next: AcpmuxRow[] | undefined;
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (!entries.has(row.id)) continue;
    const live = withLiveThought(row);
    if (live === row) continue;
    if (next === undefined) next = rows.slice();
    next[index] = live;
  }
  return next ?? rows;
}

/// `rows` as the live transcript draws them now: the streaming reply's newer text (streamingRow.ts),
/// running commands' newer output (liveToolOutput.ts) and thoughts' newer text (above). For what
/// reads the rows at a person's action: copy, Find as it opens.
export function rowsDrawnNow(rows: readonly AcpmuxRow[]): readonly AcpmuxRow[] {
  return rowsWithLiveThoughts(rowsWithLiveOutput(rowsWithStreamingRow(rows)));
}

/// Thought chunks drawn without the pane since it last drew, for the live line (turns.ts `THINKING`):
/// each is an event the turn heard. The transcript's live line pulse (conversation/liveLinePulse.ts)
/// listens here, so the line never reads "Waiting" while a thought streams and draws for none of them.
export const liveThoughtHeard = {
  subscribe(listener: () => void): () => void {
    lineListeners.add(listener);
    return () => void lineListeners.delete(listener);
  },
  get: (): number => heard,
};

/// The live line as it is now: a thought chunk drawn without the pane moves its `heardKey` on
/// (Thinking.tsx reads a new key as an event heard), after the calls drawn without it moved the
/// line (liveCallLine.ts). The same row while none was.
export function lineHeardNow(drawnLine: AcpmuxRow): AcpmuxRow {
  // A hidden call's start or end drawn without the pane moved the line itself (liveCallLine.ts).
  const row = lineCalledNow(drawnLine);
  if (heard === 0 || row.kind !== "thinking" || typeof row.heardKey !== "string") return row;
  return { ...row, heardKey: `${row.heardKey}~${heard}`, version: row.version + heard };
}

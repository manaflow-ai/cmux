// The pane's readers of the whole session list, kept as the list changes (RFD 0199 section 7). Leo, 2026-11-27:
// "wonder if we can get some ds&a proper for those situations? like among various parts of the app that could be
// liable to perf situatoins or whatever". The Steer queue (steerQueue/model.ts `steerQueue`) and the Chief dock
// (ChiefDock.tsx) each filtered, folded and sorted every chat on each list change: 1.25 ms and 1.49 ms at 10k chats,
// and a running chat's status tick is a list change. Both rank the listed chats that do not fold under a parent
// (`withoutChildren(sessions.filter(listed))`); here each keeps those chats in buckets sorted by its own order, and a
// list made from the last one by in-place replacements (sessionIndex.ts `noteReplaced`) moves only the replaced
// entries (binary insert). A replacement that could fold or unfold other chats (a parent listed or not, a chat's
// `spawnedBy` changed), or a list made any other way, builds the buckets again from the whole list.
import { replacedSince } from "./sessionIndex";
import { activityTime, folded, listed, sessionMark, type AcpmuxSessionEntry } from "./sessionList";
import type { SteerAct } from "./steerQueue/log";
import {
  STALLED_MS,
  STEER_QUEUE_LIMIT,
  steerBase,
  steerItem,
  type SteerBase,
  type SteerItem,
  type SteerQueueInput,
  type SteerReason,
} from "./steerQueue/model";

/// Entries the readers below read (tests count it: work per change, not per chat listed).
export const readerReads = { count: 0 };

/// More replaced entries than this and the list is read whole.
const PATCHED = 64;

/// The positions at which `sessions` replaced entries of `previous`, when no replacement can fold or unfold another
/// chat: through `noteReplaced` records, else (a list of the same length) by entry identity, no field read. Undefined
/// when the whole list must be read again.
export function replacedLive(
  previous: readonly AcpmuxSessionEntry[] | undefined,
  sessions: readonly AcpmuxSessionEntry[],
): number[] | undefined {
  if (!previous) return undefined;
  let at = replacedSince(previous, sessions);
  if (!at && previous.length === sessions.length) {
    at = [];
    for (let i = 0; i < sessions.length && at.length <= PATCHED; i++) if (sessions[i] !== previous[i]) at.push(i);
  }
  if (!at || at.length > PATCHED || previous.length !== sessions.length) return undefined;
  for (const i of at) {
    const before = previous[i];
    const after = sessions[i];
    readerReads.count += 1;
    if (!before || !after || before.sessionId !== after.sessionId || before.spawnedBy !== after.spawnedBy)
      return undefined;
    // A parent listed or not folds or unfolds its children.
    if (!after.spawnedBy && listed(before) !== listed(after)) return undefined;
  }
  return at;
}

type Row<B extends string = string> = { entry: AcpmuxSessionEntry; at: number; key: number; bucket: B };

/// Rows in one order: `key` ascending (equal keys, one of them infinite, are equal), then list position.
class Bucket<B extends string = string> {
  readonly rows: Row<B>[] = [];

  /// The first place not before `row`.
  private place(row: Row<B>): number {
    const rows = this.rows;
    const rowKey = row.key;
    const rowAt = row.at;
    let low = 0;
    let high = rows.length;
    while (low < high) {
      const mid = (low + high) >>> 1;
      const candidate = rows[mid]!;
      if (candidate.key !== rowKey ? candidate.key < rowKey : candidate.at < rowAt) low = mid + 1;
      else high = mid;
    }
    return low;
  }

  insert(row: Row<B>): void {
    this.rows.splice(this.place(row), 0, row);
  }

  remove(row: Row<B>): void {
    const at = this.place(row);
    if (this.rows[at] === row) this.rows.splice(at, 1);
  }

  /// Rows built in list order, sorted once.
  sortAll(): void {
    if (this.rows.length > 1) {
      this.rows.sort((left, right) => (left.key === right.key ? left.at - right.at : left.key < right.key ? -1 : 1));
    }
  }

  /// The first place whose key is above `key`.
  after(key: number): number {
    const rows = this.rows;
    let low = 0;
    let high = rows.length;
    while (low < high) {
      const mid = (low + high) >>> 1;
      if (rows[mid]!.key <= key) low = mid + 1;
      else high = mid;
    }
    return low;
  }
}

/// Live chats (listed, not folded) kept in buckets as the list changes; `makeRow` names a chat's bucket and key.
abstract class LiveBuckets<B extends string> {
  private last: readonly AcpmuxSessionEntry[] | undefined;
  private readonly parents = new Set<string>();
  private readonly byPosition = new Map<number, Row<B>>();
  /// The live rows of each id (one, unless an id is listed twice).
  protected readonly byId = new Map<string, Row<B> | Row<B>[]>();
  protected readonly buckets: Record<B, Bucket<B>>;

  constructor(private readonly names: readonly B[]) {
    const buckets = {} as Record<B, Bucket<B>>;
    for (let i = 0; i < names.length; i++) buckets[names[i]!] = new Bucket<B>();
    this.buckets = buckets;
  }

  protected abstract makeRow(entry: AcpmuxSessionEntry, at: number): Row<B> | undefined;

  protected sync(sessions: readonly AcpmuxSessionEntry[]): void {
    if (sessions === this.last) return;
    const replaced = replacedLive(this.last, sessions);
    this.last = sessions;
    if (!replaced) {
      this.build(sessions);
      return;
    }
    for (let i = 0; i < replaced.length; i++) {
      const at = replaced[i]!;
      const kept = this.byPosition.get(at);
      if (kept !== undefined) {
        this.buckets[kept.bucket].remove(kept);
        this.byPosition.delete(at);
        const id = kept.entry.sessionId;
        const existing = this.byId.get(id);
        if (existing === kept) {
          this.byId.delete(id);
        } else if (Array.isArray(existing)) {
          const idx = existing.indexOf(kept);
          if (idx >= 0) existing.splice(idx, 1);
          if (existing.length === 0) this.byId.delete(id);
          else if (existing.length === 1) this.byId.set(id, existing[0]!);
        }
      }
      this.add(sessions[at]!, at, true);
    }
  }

  private add(entry: AcpmuxSessionEntry, at: number, sorted: boolean): void {
    readerReads.count += 1;
    if (!listed(entry) || folded(entry, this.parents)) return;
    const row = this.makeRow(entry, at);
    if (row === undefined) return;
    if (sorted) this.buckets[row.bucket].insert(row);
    else this.buckets[row.bucket].rows.push(row);
    this.byPosition.set(at, row);
    const id = entry.sessionId;
    const existing = this.byId.get(id);
    if (existing === undefined) this.byId.set(id, row);
    else if (Array.isArray(existing)) existing.push(row);
    else this.byId.set(id, [existing, row]);
  }

  private build(sessions: readonly AcpmuxSessionEntry[]): void {
    const parents = this.parents;
    parents.clear();
    const len = sessions.length;
    for (let i = 0; i < len; i++) {
      const entry = sessions[i]!;
      if (listed(entry) && !entry.spawnedBy) parents.add(entry.sessionId);
    }
    this.byPosition.clear();
    this.byId.clear();
    for (let i = 0; i < this.names.length; i++) this.buckets[this.names[i]!].rows.length = 0;
    for (let at = 0; at < len; at++) this.add(sessions[at]!, at, false);
    for (let i = 0; i < this.names.length; i++) this.buckets[this.names[i]!].sortAll();
  }
}

function collectRange(
  rows: readonly Row<SteerBase>[],
  from: number,
  to: number,
  reason: SteerReason,
  entries: AcpmuxSessionEntry[],
  reasons: SteerReason[],
): void {
  for (let i = from; i < to && entries.length < STEER_QUEUE_LIMIT; i++) {
    entries.push(rows[i]!.entry);
    reasons.push(reason);
  }
}

function emitRangeNoLog(
  rows: readonly Row<SteerBase>[],
  from: number,
  to: number,
  reason: SteerReason,
  out: SteerItem[],
): void {
  for (let i = from; i < to && out.length < STEER_QUEUE_LIMIT; i++) {
    readerReads.count += 1;
    out.push(steerItem(rows[i]!.entry, reason, undefined));
  }
}

/// `steerQueue` (steerQueue/model.ts), the same items, read through buckets: a change moves the replaced chats only,
/// and the 30 s tick of its ages reads no chat but the nine it draws: a working chat is stalled once its last
/// activity is `STALLED_MS` old, so the stalled ones are the oldest of the working bucket, found by binary search.
export class SteerQueueReader extends LiveBuckets<SteerBase> {
  constructor() {
    super(["ask", "failed", "working", "review"]);
  }

  protected makeRow(entry: AcpmuxSessionEntry, at: number): Row<SteerBase> | undefined {
    if (entry.unsent) return undefined;
    const base = steerBase(entry);
    if (!base) return undefined;
    // `review` newest first, the others the longest wait first (an unknown time last).
    const activity = activityTime(entry);
    return { entry, at, key: base === "review" ? -(activity ?? 0) : (activity ?? Infinity), bucket: base };
  }

  read({ sessions, now, log = [] }: SteerQueueInput): SteerItem[] {
    this.sync(sessions);
    const { ask, failed, working, review } = this.buckets;
    const stalledEnd = working.after(now - STALLED_MS);
    if (log.length === 0) {
      const out: SteerItem[] = [];
      emitRangeNoLog(ask.rows, 0, ask.rows.length, "ask", out);
      if (out.length < STEER_QUEUE_LIMIT) emitRangeNoLog(failed.rows, 0, failed.rows.length, "failed", out);
      if (out.length < STEER_QUEUE_LIMIT) emitRangeNoLog(working.rows, 0, stalledEnd, "stalled", out);
      if (out.length < STEER_QUEUE_LIMIT) emitRangeNoLog(review.rows, 0, review.rows.length, "review", out);
      if (out.length < STEER_QUEUE_LIMIT) emitRangeNoLog(working.rows, stalledEnd, working.rows.length, "running", out);
      return out;
    }
    const pickedEntries: AcpmuxSessionEntry[] = [];
    const pickedReasons: SteerReason[] = [];
    collectRange(ask.rows, 0, ask.rows.length, "ask", pickedEntries, pickedReasons);
    if (pickedEntries.length < STEER_QUEUE_LIMIT)
      collectRange(failed.rows, 0, failed.rows.length, "failed", pickedEntries, pickedReasons);
    if (pickedEntries.length < STEER_QUEUE_LIMIT)
      collectRange(working.rows, 0, stalledEnd, "stalled", pickedEntries, pickedReasons);
    if (pickedEntries.length < STEER_QUEUE_LIMIT)
      collectRange(review.rows, 0, review.rows.length, "review", pickedEntries, pickedReasons);
    if (pickedEntries.length < STEER_QUEUE_LIMIT)
      collectRange(working.rows, stalledEnd, working.rows.length, "running", pickedEntries, pickedReasons);
    const pickedLen = pickedEntries.length;
    if (pickedLen === 0) return [];
    const lastAct = new Map<string, SteerAct | undefined>();
    for (let i = 0; i < pickedLen; i++) lastAct.set(pickedEntries[i]!.sessionId, undefined);
    let remaining = lastAct.size;
    for (let i = log.length - 1; i >= 0 && remaining > 0; i--) {
      const act = log[i]!;
      if (lastAct.has(act.sessionId) && lastAct.get(act.sessionId) === undefined) {
        lastAct.set(act.sessionId, act);
        remaining -= 1;
      }
    }
    const out: SteerItem[] = [];
    for (let i = 0; i < pickedLen; i++) {
      const entry = pickedEntries[i]!;
      readerReads.count += 1;
      out.push(steerItem(entry, pickedReasons[i]!, lastAct.get(entry.sessionId)));
    }
    return out;
  }
}

/// A chat's place in the Chief dock: what waits on the person first, then the newest activity.
export function chiefUrgency(session: AcpmuxSessionEntry, selected: boolean): number {
  switch (sessionMark(session, selected)) {
    case "input":
      return 5;
    case "error":
      return 4;
    case "running":
      return 3;
    case "unread":
      return 2;
    default:
      return 1;
  }
}

/// The Chief dock's ranking as it was (ChiefDock.tsx before RFD 0199): every live chat sorted. The oracle of
/// `ChiefRanking`.
export function chiefRankedBySort(
  sessions: readonly AcpmuxSessionEntry[],
  currentId: string | undefined,
  cards: number,
): { cards: AcpmuxSessionEntry[]; attention: number } {
  const live: AcpmuxSessionEntry[] = [];
  const parents = new Set<string>();
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    if (!listed(entry)) continue;
    live.push(entry);
    if (!entry.spawnedBy) parents.add(entry.sessionId);
  }
  const ranked: AcpmuxSessionEntry[] = [];
  let attention = 0;
  for (let i = 0; i < live.length; i += 1) {
    const entry = live[i]!;
    if (folded(entry, parents)) continue;
    ranked.push(entry);
    if (chiefUrgency(entry, entry.sessionId === currentId) >= 4) attention += 1;
  }
  ranked.sort(
    (left, right) =>
      chiefUrgency(right, right.sessionId === currentId) - chiefUrgency(left, left.sessionId === currentId) ||
      (activityTime(right) ?? 0) - (activityTime(left) ?? 0),
  );
  return { cards: ranked.slice(0, cards), attention };
}

type Urgency = "u5" | "u4" | "u3" | "u2" | "u1";
const URGENCIES: readonly Urgency[] = ["u5", "u4", "u3", "u2", "u1"];
const URGENCY_BY_RANK: readonly Urgency[] = ["u1", "u1", "u2", "u3", "u4", "u5"];
const RANK_OF_URGENCY: Readonly<Record<Urgency, number>> = { u5: 5, u4: 4, u3: 3, u2: 2, u1: 1 };

/// The Chief dock's first cards and its count of chats that wait, read through urgency buckets sorted by activity:
/// a change moves the replaced chats only, and a read takes the first cards without a sort. Being the open chat only
/// unmarks an unread one (urgency 2 to 1), so the open chat is ranked again on its own among the first cards (found
/// by id, not by a walk).
export class ChiefRanking extends LiveBuckets<Urgency> {
  constructor() {
    super(URGENCIES);
  }

  protected makeRow(entry: AcpmuxSessionEntry, at: number): Row<Urgency> {
    return { entry, at, key: -(activityTime(entry) ?? 0), bucket: URGENCY_BY_RANK[chiefUrgency(entry, false)]! };
  }

  read(
    sessions: readonly AcpmuxSessionEntry[],
    currentId: string | undefined,
    cards: number,
  ): { cards: AcpmuxSessionEntry[]; attention: number } {
    this.sync(sessions);
    // Selection never changes urgency 4 or 5.
    const attention = this.buckets.u5.rows.length + this.buckets.u4.rows.length;
    if (cards <= 0) return { cards: [], attention };
    const current = currentId !== undefined ? this.byId.get(currentId) : undefined;
    // Fast path: when no open chat changes urgency under selection, buckets are already in exact order.
    if (
      current === undefined ||
      (!Array.isArray(current) && chiefUrgency(current.entry, true) === RANK_OF_URGENCY[current.bucket])
    ) {
      const out: AcpmuxSessionEntry[] = [];
      for (let rank = 0; rank < URGENCIES.length && out.length < cards; rank++) {
        const rows = this.buckets[URGENCIES[rank]!].rows;
        for (let i = 0; i < rows.length && out.length < cards; i++) {
          out.push(rows[i]!.entry);
        }
      }
      readerReads.count += out.length;
      return { cards: out, attention };
    }
    const candidates: { row: Row<Urgency>; urgency: number }[] = [];
    // The first cards but the open chat, then the open chat at its own urgency, as selected.
    for (let rank = 0; rank < URGENCIES.length && candidates.length < cards; rank++) {
      const rows = this.buckets[URGENCIES[rank]!].rows;
      const urgency = 5 - rank;
      for (let i = 0; i < rows.length && candidates.length < cards; i++) {
        const row = rows[i]!;
        if (row.entry.sessionId !== currentId) candidates.push({ row, urgency });
      }
    }
    if (Array.isArray(current)) {
      for (let i = 0; i < current.length; i++) {
        const row = current[i]!;
        candidates.push({ row, urgency: chiefUrgency(row.entry, true) });
      }
    } else {
      candidates.push({ row: current, urgency: chiefUrgency(current.entry, true) });
    }
    readerReads.count += candidates.length;
    candidates.sort(
      (left, right) => right.urgency - left.urgency || left.row.key - right.row.key || left.row.at - right.row.at,
    );
    const take = Math.min(cards, candidates.length);
    const out: AcpmuxSessionEntry[] = [];
    for (let i = 0; i < take; i++) out.push(candidates[i]!.row.entry);
    return { cards: out, attention };
  }
}

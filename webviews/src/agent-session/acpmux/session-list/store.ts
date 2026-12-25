/** Page-side projection for the session-list driver (row 7d).
 *
 * The driver owns list membership and continuation. The document keeps one row map keyed by
 * origin/chat id and each sid keeps only membership keys into that map. Rows are never trimmed by
 * insertion order here; a driver over-limit is reported as an error.
 *
 * Incremental view maintenance (DBSP-style ΔInput -> ΔView):
 * - A reverse membership index (`rowViews: Map<key, view | Set<view>>`, inline for the common
 *   single-holder case) routes each row mutation directly to the exact slots and questions holding
 *   that key in O(fanout(key)), instead of scanning all sids and slots. Removing the last view for
 *   a key deletes it from both `rowViews` and `rows`, keeping memory strictly O(N) with zero leaks.
 * - Each slot and question maintains an `IncrementalOrderedView` over its sorted entries with
 *   coalesced algebraic deltas (`pendingDelta`: +1 upsert / -1 remove). Settling a single-row
 *   update or small batch patches the sorted view in O(log N) comparisons (or O(|Δ| log |Δ| + N)
 *   two-pointer merge without re-comparing unchanged rows). Large bulk deltas invalidate into the
 *   fast bulk-sort path in O(1) without allocating delta maps or secondary lookup maps, ensuring
 *   zero regression cliff on bulk loads or reconnects.
 */

export type SessionListRow = { sessionId: string; [key: string]: unknown };
export type SessionListKey = { origin: string; chatId: string };
export type SessionListOrigin = { origin: string; state: string };
export type SessionListQuestionState = "pending" | "complete" | "failed" | "closed";
export type SessionListQuestion = {
  id: string;
  kind: string;
  rows: readonly SessionListRow[];
  hasBefore: boolean;
  hasAfter: boolean;
  complete: boolean;
  state: SessionListQuestionState;
  error?: string;
  coldUnread: boolean;
  deeper: readonly SessionListKey[];
  missing: readonly SessionListKey[];
  unknown: readonly SessionListKey[];
};

export type SessionListSnapshot = {
  readonly sid: string;
  readonly slots: ReadonlyMap<string, readonly SessionListRow[]>;
  readonly slotComplete: ReadonlyMap<string, boolean>;
  readonly questions: ReadonlyMap<string, SessionListQuestion>;
  readonly origins: ReadonlyMap<string, SessionListOrigin>;
  readonly ready: boolean;
  readonly off?: string;
  readonly error?: string;
};

export type SessionListBatch = { batch: number; changes: readonly unknown[] };

export type SessionListChange =
  | {
      kind: "rows";
      sid: string;
      slot: string;
      upserts: readonly SessionListRow[];
      remove: readonly SessionListKey[];
      complete: boolean;
    }
  | {
      kind: "page";
      sid: string;
      id: string;
      rows: readonly SessionListRow[];
      hasBefore: boolean;
      hasAfter: boolean;
      complete: boolean;
      coldUnread: boolean;
      deeper: readonly SessionListKey[];
      missing: readonly SessionListKey[];
      unknown: readonly SessionListKey[];
    }
  | { kind: "on"; sid: string }
  | { kind: "origin"; sid: string; origin: string; state: string }
  | { kind: "off"; sid?: string; code: string }
  | { kind: "error"; sid?: string; id?: string; code: string };

export const LIST_MAX_ROWS = 200;
export const LIST_MAX_QUESTIONS = 16;
export const LIST_MAX_WANTS = 4_096;

const EMPTY_ROWS: readonly SessionListRow[] = Object.freeze([]);
const EMPTY_KEYS: readonly SessionListKey[] = Object.freeze([]);

const keyOf = (row: SessionListRow): string =>
  `${typeof row.origin === "string" ? row.origin : "local"}\u0000${row.sessionId}`;
const refOf = (ref: SessionListKey): string => `${ref.origin}\u0000${ref.chatId}`;

/** Stable newest-first order shared by the driver projection and page slots. */
export function sessionListOrder(row: SessionListRow): [number, string, string] {
  const activity =
    typeof row.updatedMs === "number" ? row.updatedMs : typeof row.lastActivity === "number" ? row.lastActivity : 0;
  const origin = typeof row.origin === "string" ? row.origin : "local";
  const id = typeof row.chatId === "string" ? row.chatId : row.sessionId;
  return [activity, origin, id];
}

function normalizeRow(value: SessionListRow): SessionListRow | null {
  const id =
    typeof value.sessionId === "string" && value.sessionId
      ? value.sessionId
      : typeof value.chatId === "string" && value.chatId
        ? value.chatId
        : undefined;
  return id ? (typeof value.sessionId === "string" ? value : { ...value, sessionId: id }) : null;
}

type OrderedEntry = {
  key: string;
  row: SessionListRow;
  activity: number;
  origin: string;
  id: string;
  /** Monotonic membership insertion order so equal (activity, origin, id) ties match stable Map iteration. */
  seq: number;
};

function compareOrderFields(
  aActivity: number,
  aOrigin: string,
  aId: string,
  bActivity: number,
  bOrigin: string,
  bId: string,
): number {
  return (
    bActivity - aActivity ||
    (aOrigin === bOrigin ? 0 : aOrigin.localeCompare(bOrigin)) ||
    (aId === bId ? 0 : aId.localeCompare(bId))
  );
}

function compareEntries(a: OrderedEntry, b: OrderedEntry): number {
  return compareOrderFields(a.activity, a.origin, a.id, b.activity, b.origin, b.id) || a.seq - b.seq;
}

function compareEntriesLoose(a: OrderedEntry, b: OrderedEntry): number {
  return compareOrderFields(a.activity, a.origin, a.id, b.activity, b.origin, b.id);
}

function lowerBound(entries: readonly OrderedEntry[], target: OrderedEntry, low = 0, high = entries.length): number {
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (compareEntries(entries[mid]!, target) < 0) low = mid + 1;
    else high = mid;
  }
  return low;
}

function findEntryIndex(entries: readonly OrderedEntry[], target: OrderedEntry): number {
  const index = lowerBound(entries, target);
  if (index < entries.length && entries[index]!.key === target.key) return index;
  // Defensive fallback in case locale collation shifts; never triggers on normal total-order inputs.
  for (let i = 0; i < entries.length; i += 1) {
    if (entries[i]!.key === target.key) return i;
  }
  return -1;
}

function makeEntry(key: string, row: SessionListRow, seq: number): OrderedEntry {
  const order = sessionListOrder(row);
  return { key, row, activity: order[0], origin: order[1], id: order[2], seq };
}

interface RowRegistry {
  readonly rows: Map<string, SessionListRow>;
  attach(key: string, view: IncrementalOrderedView): void;
  detach(key: string, view: IncrementalOrderedView): void;
  notifyOthersUpdated(key: string, source: IncrementalOrderedView, touched?: Set<string>): void;
}

/** Incrementally maintained ordered projection of a single slot or question. */
class IncrementalOrderedView {
  readonly owner: SidList;
  readonly kind: "slot" | "question";
  name: string;
  private memberSeq = new Map<string, number>();
  private nextSeq = 0;
  private entries: OrderedEntry[] = [];
  /** Mutable row mirror built lazily on the first incremental settle (never allocated during bulk rebuilds). */
  private rows: SessionListRow[] | undefined;
  /** Key -> materialized entry, built lazily on the first incremental settle (never allocated during bulk rebuilds). */
  private byKey: Map<string, OrderedEntry> | undefined;
  /** Coalesced algebraic delta since the last `settle()` (+1 upsert / -1 remove). */
  private pendingDelta = new Map<string, "upsert" | "remove">();
  private materialized = false;
  private hasNonFinite = false;
  private frozen: readonly SessionListRow[] = EMPTY_ROWS;

  constructor(owner: SidList, kind: "slot" | "question", name: string) {
    this.owner = owner;
    this.kind = kind;
    this.name = name;
  }

  get size(): number {
    return this.memberSeq.size;
  }

  has(key: string): boolean {
    return this.memberSeq.has(key);
  }

  keys(): IterableIterator<string> {
    return this.memberSeq.keys();
  }

  /** Threshold above which a delta batch switches to direct bulk rebuild to avoid any O(N) delta-map overhead. */
  private bulkThreshold(): number {
    return Math.max(32, this.entries.length >>> 3);
  }

  /** Drops incremental caches so the next `settle()` runs one direct bulk rebuild (O(1)). */
  invalidateForBulk(): void {
    if (!this.materialized) return;
    this.materialized = false;
    this.pendingDelta.clear();
    this.byKey = undefined;
    this.rows = undefined;
  }

  /** Pre-checks whether an incoming batch exceeds the incremental delta budget and invalidates early. */
  prepareBatch(changeCount: number): void {
    if (this.materialized && (this.hasNonFinite || this.pendingDelta.size + changeCount > this.bulkThreshold())) {
      this.invalidateForBulk();
    }
  }

  /** Adds `key` if absent (assigning a monotonic insertion seq) and records a +1 delta. Returns true if newly added. */
  addOrUpdate(key: string): boolean {
    const added = !this.memberSeq.has(key);
    if (added) this.memberSeq.set(key, ++this.nextSeq);
    if (this.materialized) {
      this.pendingDelta.set(key, "upsert");
      if (this.pendingDelta.size > this.bulkThreshold()) this.invalidateForBulk();
    }
    return added;
  }

  /** Records that an existing member's row payload changed in the shared `rows` table. */
  markUpdated(key: string): void {
    if (this.materialized && this.memberSeq.has(key)) {
      this.pendingDelta.set(key, "upsert");
      if (this.pendingDelta.size > this.bulkThreshold()) this.invalidateForBulk();
    }
  }

  /** Removes `key` if present and records a -1 delta (cancelling +1 if not yet materialized). Returns true if removed. */
  remove(key: string): boolean {
    if (!this.memberSeq.delete(key)) return false;
    if (this.materialized) {
      if (this.byKey) {
        if (this.byKey.has(key)) this.pendingDelta.set(key, "remove");
        else this.pendingDelta.delete(key);
      } else {
        this.pendingDelta.set(key, "remove");
      }
      if (this.pendingDelta.size > this.bulkThreshold()) this.invalidateForBulk();
    }
    return true;
  }

  /** Replaces all members with `keys` in iteration order (used by `applyPage`). */
  replaceAll(keys: Iterable<string>): void {
    this.memberSeq.clear();
    this.nextSeq = 0;
    for (const key of keys) {
      if (!this.memberSeq.has(key)) this.memberSeq.set(key, ++this.nextSeq);
    }
    this.entries = [];
    this.rows = undefined;
    this.byKey = undefined;
    this.pendingDelta.clear();
    this.materialized = false;
    this.hasNonFinite = false;
  }

  clear(): void {
    this.memberSeq.clear();
    this.nextSeq = 0;
    this.entries = [];
    this.rows = undefined;
    this.byKey = undefined;
    this.pendingDelta.clear();
    this.materialized = false;
    this.hasNonFinite = false;
    this.frozen = EMPTY_ROWS;
  }

  /** Lazily initializes incremental lookup structures on the first incremental settle after a bulk build. */
  private ensureIncrementalState(): { byKey: Map<string, OrderedEntry>; rows: SessionListRow[] } {
    if (!this.byKey) {
      const byKey = new Map<string, OrderedEntry>();
      const entries = this.entries;
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        byKey.set(entry.key, entry);
      }
      this.byKey = byKey;
    }
    if (!this.rows) {
      const entries = this.entries;
      const rows = new Array<SessionListRow>(entries.length);
      for (let i = 0; i < entries.length; i += 1) rows[i] = entries[i]!.row;
      this.rows = rows;
    }
    return { byKey: this.byKey, rows: this.rows };
  }

  /** Materializes the coalesced delta into a frozen newest-first snapshot. */
  settle(storeRows: ReadonlyMap<string, SessionListRow>): readonly SessionListRow[] {
    if (this.memberSeq.size === 0) {
      if (this.entries.length > 0 || !this.materialized) {
        this.entries = [];
        this.rows = undefined;
        this.byKey = undefined;
        this.pendingDelta.clear();
        this.hasNonFinite = false;
        this.materialized = true;
        this.frozen = EMPTY_ROWS;
      } else {
        this.pendingDelta.clear();
      }
      return this.frozen;
    }

    if (!this.materialized) return this.bulkRebuild(storeRows);
    const deltaSize = this.pendingDelta.size;
    if (deltaSize === 0) return this.frozen;

    if (this.hasNonFinite || deltaSize > this.bulkThreshold()) {
      return this.bulkRebuild(storeRows);
    }

    if (deltaSize === 1) {
      const first = this.pendingDelta.entries().next().value as [string, "upsert" | "remove"];
      this.pendingDelta.clear();
      return this.applySingleDelta(first[0], first[1], storeRows);
    }

    return this.applySmallBatchDelta(storeRows);
  }

  private applySingleDelta(
    key: string,
    op: "upsert" | "remove",
    storeRows: ReadonlyMap<string, SessionListRow>,
  ): readonly SessionListRow[] {
    const { byKey, rows } = this.ensureIncrementalState();
    const oldEntry = byKey.get(key);
    const seq = this.memberSeq.get(key);
    const row = op === "upsert" && seq !== undefined ? storeRows.get(key) : undefined;

    // Retraction (-1) only.
    if (row === undefined || seq === undefined) {
      if (!oldEntry) return this.frozen;
      const oldIdx = findEntryIndex(this.entries, oldEntry);
      if (oldIdx < 0) return this.bulkRebuild(storeRows);
      const last = this.entries.length - 1;
      if (oldIdx < last) {
        this.entries.copyWithin(oldIdx, oldIdx + 1);
        rows.copyWithin(oldIdx, oldIdx + 1);
      }
      this.entries.pop();
      rows.pop();
      byKey.delete(key);
      this.frozen = rows.length === 0 ? EMPTY_ROWS : Object.freeze(rows.slice());
      return this.frozen;
    }

    const nextEntry = makeEntry(key, row, seq);
    if (!Number.isFinite(nextEntry.activity)) {
      this.hasNonFinite = true;
      return this.bulkRebuild(storeRows);
    }

    // Pure insertion (+1).
    if (!oldEntry) {
      const insertIdx = lowerBound(this.entries, nextEntry);
      const prevLen = this.entries.length;
      this.entries.push(nextEntry);
      rows.push(row);
      if (insertIdx < prevLen) {
        this.entries.copyWithin(insertIdx + 1, insertIdx, prevLen);
        rows.copyWithin(insertIdx + 1, insertIdx, prevLen);
        this.entries[insertIdx] = nextEntry;
        rows[insertIdx] = row;
      }
      byKey.set(key, nextEntry);
      this.frozen = Object.freeze(rows.slice());
      return this.frozen;
    }

    // Replacement (-1 old, +1 new).
    const oldIdx = findEntryIndex(this.entries, oldEntry);
    if (oldIdx < 0) return this.bulkRebuild(storeRows);
    const cmp = compareEntries(nextEntry, oldEntry);
    if (cmp === 0) {
      // Same exact order key (e.g. status, title, unread, or doing update): O(1) slot patch.
      this.entries[oldIdx] = nextEntry;
      rows[oldIdx] = row;
    } else if (cmp < 0) {
      // Moved toward index 0 (newer activity).
      const targetIdx =
        oldIdx === 0 || compareEntries(this.entries[oldIdx - 1]!, nextEntry) < 0
          ? oldIdx
          : lowerBound(this.entries, nextEntry, 0, oldIdx);
      if (targetIdx < oldIdx) {
        this.entries.copyWithin(targetIdx + 1, targetIdx, oldIdx);
        rows.copyWithin(targetIdx + 1, targetIdx, oldIdx);
      }
      this.entries[targetIdx] = nextEntry;
      rows[targetIdx] = row;
    } else {
      // Moved toward the tail (older activity).
      const len = this.entries.length;
      const targetIdx =
        oldIdx + 1 === len || compareEntries(nextEntry, this.entries[oldIdx + 1]!) < 0
          ? oldIdx
          : lowerBound(this.entries, nextEntry, oldIdx + 1, len) - 1;
      if (targetIdx > oldIdx) {
        this.entries.copyWithin(oldIdx, oldIdx + 1, targetIdx + 1);
        rows.copyWithin(oldIdx, oldIdx + 1, targetIdx + 1);
      }
      this.entries[targetIdx] = nextEntry;
      rows[targetIdx] = row;
    }
    byKey.set(key, nextEntry);
    this.frozen = Object.freeze(rows.slice());
    return this.frozen;
  }

  private applySmallBatchDelta(storeRows: ReadonlyMap<string, SessionListRow>): readonly SessionListRow[] {
    const { byKey, rows } = this.ensureIncrementalState();
    const retracted = new Set<string>();
    const inserted: OrderedEntry[] = [];
    let allRankPreserving = true;
    let sawNonFinite = false;
    let removedExisting = 0;

    for (const [key, op] of this.pendingDelta) {
      retracted.add(key);
      const oldEntry = byKey.get(key);
      if (oldEntry) removedExisting += 1;
      if (op === "remove") {
        allRankPreserving = false;
        continue;
      }
      const seq = this.memberSeq.get(key);
      const row = seq !== undefined ? storeRows.get(key) : undefined;
      if (row === undefined || seq === undefined) {
        allRankPreserving = false;
        continue;
      }
      const nextEntry = makeEntry(key, row, seq);
      if (!Number.isFinite(nextEntry.activity)) sawNonFinite = true;
      if (!oldEntry || compareEntries(nextEntry, oldEntry) !== 0) {
        allRankPreserving = false;
      }
      inserted.push(nextEntry);
    }
    this.pendingDelta.clear();

    if (sawNonFinite) {
      this.hasNonFinite = true;
      return this.bulkRebuild(storeRows);
    }

    // All deltas are rank-preserving value updates on existing keys: patch in place with O(|Δ| log N) lookups.
    if (allRankPreserving) {
      for (const nextEntry of inserted) {
        const oldEntry = byKey.get(nextEntry.key)!;
        const oldIdx = findEntryIndex(this.entries, oldEntry);
        if (oldIdx < 0) return this.bulkRebuild(storeRows);
        this.entries[oldIdx] = nextEntry;
        rows[oldIdx] = nextEntry.row;
        byKey.set(nextEntry.key, nextEntry);
      }
      this.frozen = Object.freeze(rows.slice());
      return this.frozen;
    }

    // DBSP two-pointer merge: sort only the |Δ| inserted entries (O(|Δ| log |Δ|)), then merge with the
    // already-sorted unchanged entries (O(N)) without re-comparing any pair of unchanged rows.
    for (const key of retracted) byKey.delete(key);
    inserted.sort(compareEntries);
    for (const entry of inserted) byKey.set(entry.key, entry);

    const oldEntries = this.entries;
    const oldLen = oldEntries.length;
    const insLen = inserted.length;
    const finalLen = oldLen - removedExisting + insLen;
    const nextEntries = new Array<OrderedEntry>(finalLen);
    const nextRows = new Array<SessionListRow>(finalLen);
    let i = 0;
    let j = 0;
    let w = 0;
    while (i < oldLen && j < insLen) {
      const oldEntry = oldEntries[i]!;
      if (retracted.has(oldEntry.key)) {
        i += 1;
        continue;
      }
      const insEntry = inserted[j]!;
      if (compareEntries(oldEntry, insEntry) <= 0) {
        nextEntries[w] = oldEntry;
        nextRows[w] = oldEntry.row;
        w += 1;
        i += 1;
      } else {
        nextEntries[w] = insEntry;
        nextRows[w] = insEntry.row;
        w += 1;
        j += 1;
      }
    }
    while (i < oldLen) {
      const oldEntry = oldEntries[i]!;
      if (!retracted.has(oldEntry.key)) {
        nextEntries[w] = oldEntry;
        nextRows[w] = oldEntry.row;
        w += 1;
      }
      i += 1;
    }
    while (j < insLen) {
      const insEntry = inserted[j]!;
      nextEntries[w] = insEntry;
      nextRows[w] = insEntry.row;
      w += 1;
      j += 1;
    }
    if (w !== finalLen) {
      nextEntries.length = w;
      nextRows.length = w;
    }

    this.entries = nextEntries;
    this.rows = nextRows;
    this.frozen = w === 0 ? EMPTY_ROWS : Object.freeze(nextRows.slice());
    return this.frozen;
  }

  private bulkRebuild(storeRows: ReadonlyMap<string, SessionListRow>): readonly SessionListRow[] {
    const entries = new Array<OrderedEntry>(this.memberSeq.size);
    let count = 0;
    let sawNonFinite = false;
    for (const [key, seq] of this.memberSeq) {
      const row = storeRows.get(key);
      if (!row) continue;
      const entry = makeEntry(key, row, seq);
      if (!Number.isFinite(entry.activity)) sawNonFinite = true;
      entries[count] = entry;
      count += 1;
    }
    if (count !== entries.length) entries.length = count;
    entries.sort(sawNonFinite ? compareEntriesLoose : compareEntries);
    const frozenRows = new Array<SessionListRow>(count);
    for (let i = 0; i < count; i += 1) {
      frozenRows[i] = entries[i]!.row;
    }
    this.entries = entries;
    this.rows = undefined;
    this.byKey = undefined;
    this.pendingDelta.clear();
    this.hasNonFinite = sawNonFinite;
    this.materialized = true;
    this.frozen = count === 0 ? EMPTY_ROWS : Object.freeze(frozenRows);
    return this.frozen;
  }
}

class SidList {
  readonly sid: string;
  private slots = new Map<string, IncrementalOrderedView>();
  private slotComplete = new Map<string, boolean>();
  private questions = new Map<string, SessionListQuestion>();
  private questionOrder = new Map<string, number>();
  private questionViews = new Map<string, IncrementalOrderedView>();
  private origins = new Map<string, SessionListOrigin>();
  private snapshot: SessionListSnapshot;
  private changed = false;
  private dirtyAll = true;
  private dirtySlots = new Set<string>();
  private dirtyQuestions = new Set<string>();
  private dirtyOrigins = false;
  private ready = false;
  private off: string | undefined;
  private error: string | undefined;
  private pendingPages = new Map<string, Extract<SessionListChange, { kind: "page" }>>();

  constructor(
    sid: string,
    private readonly registry: RowRegistry,
    private readonly nextQuestionOrder: () => number,
  ) {
    this.sid = sid;
    this.snapshot = {
      sid,
      slots: new Map(),
      slotComplete: new Map(),
      questions: new Map(),
      origins: new Map(),
      ready: false,
    };
    this.snapshot = this.build();
  }

  get current(): SessionListSnapshot {
    return this.snapshot;
  }

  markViewDirty(view: IncrementalOrderedView): void {
    this.changed = true;
    if (view.kind === "slot") this.dirtySlots.add(view.name);
    else this.dirtyQuestions.add(view.name);
  }

  questionAsked(id: string, kind: string): void {
    let active = 0;
    for (const question of this.questions.values()) {
      if (question.state === "pending") active += 1;
    }
    if (active >= LIST_MAX_QUESTIONS) throw new Error("list.busy");
    if (this.questions.size >= LIST_MAX_QUESTIONS) {
      let evict: string | undefined;
      let evictOrder = Number.POSITIVE_INFINITY;
      for (const [questionId, order] of this.questionOrder) {
        if (this.questions.get(questionId)?.state !== "pending" && order < evictOrder) {
          evictOrder = order;
          evict = questionId;
        }
      }
      if (evict) {
        this.releaseQuestionRows(evict);
        this.questions.delete(evict);
        this.questionOrder.delete(evict);
        this.dirtyQuestions.add(evict);
      }
    }
    this.questions.set(id, {
      id,
      kind,
      rows: EMPTY_ROWS,
      hasBefore: false,
      hasAfter: false,
      complete: false,
      state: "pending",
      coldUnread: false,
      deeper: EMPTY_KEYS,
      missing: EMPTY_KEYS,
      unknown: EMPTY_KEYS,
    });
    this.questionOrder.set(id, this.nextQuestionOrder());
    this.dirtyQuestions.add(id);
  }

  renameQuestion(from: string, to: string): void {
    if (from === to) return;
    const question = this.questions.get(from);
    if (question) {
      this.questions.delete(from);
      this.questionOrder.set(to, this.questionOrder.get(from) ?? this.nextQuestionOrder());
      this.questionOrder.delete(from);
      this.questions.set(to, { ...question, id: to });
      const view = this.questionViews.get(from);
      if (view) {
        this.questionViews.delete(from);
        view.name = to;
        this.questionViews.set(to, view);
      }
      this.dirtyQuestions.add(from);
      this.dirtyQuestions.add(to);
    }
    const pending = this.pendingPages.get(from) ?? this.pendingPages.get(to);
    if (pending) {
      this.pendingPages.delete(from);
      this.pendingPages.delete(to);
      this.applyPage({ ...pending, id: to });
    }
  }

  closeQuestion(id: string): boolean {
    const question = this.questions.get(id);
    if (!question) return false;
    if (question.state === "pending") {
      this.questions.set(id, { ...question, state: "closed", complete: false });
      this.releaseQuestionRows(id);
      this.dirtyQuestions.add(id);
      this.changed = true;
    } else {
      this.releaseQuestionRows(id);
      this.questions.delete(id);
      this.questionOrder.delete(id);
      this.dirtyQuestions.add(id);
      this.changed = true;
    }
    return true;
  }

  private releaseQuestionRows(id: string): void {
    const view = this.questionViews.get(id);
    if (!view) return;
    for (const key of view.keys()) this.registry.detach(key, view);
    view.clear();
    this.questionViews.delete(id);
  }

  apply(change: SessionListChange, touched?: Set<string>): void {
    if (change.sid && change.sid !== this.sid) return;
    switch (change.kind) {
      case "rows":
        this.applyRows(change, touched);
        return;
      case "page": {
        if (change.rows.length > LIST_MAX_ROWS) {
          this.error = "list.rows";
          this.changed = true;
          return;
        }
        if (!this.questions.has(change.id)) {
          if (this.pendingPages.size >= LIST_MAX_QUESTIONS) {
            const oldest = this.pendingPages.keys().next().value;
            if (oldest) this.pendingPages.delete(oldest);
          }
          this.pendingPages.set(change.id, change);
          return;
        }
        this.applyPage(change, touched);
        return;
      }
      case "origin":
        if (this.origins.get(change.origin)?.state !== change.state) {
          this.origins.set(change.origin, { origin: change.origin, state: change.state });
          this.dirtyOrigins = true;
        }
        this.changed = true;
        return;
      case "on":
        this.off = undefined;
        this.changed = true;
        return;
      case "off":
        this.off = change.code;
        this.changed = true;
        return;
      case "error":
        if (change.id) {
          const question = this.questions.get(change.id);
          if (question) {
            this.questions.set(change.id, { ...question, state: "failed", complete: false, error: change.code });
            this.changed = true;
          }
        }
    }
  }

  private applyRows(change: Extract<SessionListChange, { kind: "rows" }>, touched?: Set<string>): void {
    this.dirtySlots.add(change.slot);
    let slot = this.slots.get(change.slot);
    const slotExisted = slot !== undefined;
    if (!slot) slot = new IncrementalOrderedView(this, "slot", change.slot);

    if (change.slot !== "live") {
      let removalCount = 0;
      for (const ref of change.remove) {
        if (slot.has(refOf(ref))) removalCount += 1;
      }
      let additionCount = 0;
      for (const raw of change.upserts) {
        const row = normalizeRow(raw);
        if (row && !slot.has(keyOf(row))) additionCount += 1;
      }
      if (slot.size - removalCount + additionCount > LIST_MAX_ROWS) {
        this.error = "list.rows";
        this.changed = true;
        return;
      }
    }

    slot.prepareBatch(change.upserts.length + change.remove.length);

    for (const ref of change.remove) {
      const key = refOf(ref);
      if (slot.remove(key)) {
        this.registry.detach(key, slot);
      }
    }

    for (const raw of change.upserts) {
      const row = normalizeRow(raw);
      if (!row) continue;
      const key = keyOf(row);
      this.registry.rows.set(key, row);
      const added = slot.addOrUpdate(key);
      if (added) this.registry.attach(key, slot);
      // Route Δkey directly to all other slots/questions/sids holding this key via reverse index.
      this.registry.notifyOthersUpdated(key, slot, touched);
    }

    if (!slotExisted) this.slots.set(change.slot, slot);
    this.slotComplete.set(change.slot, change.complete);
    this.ready = true;
    this.changed = true;
  }

  private applyPage(change: Extract<SessionListChange, { kind: "page" }>, touched?: Set<string>): void {
    const question = this.questions.get(change.id);
    if (!question) return;
    const normalizedRows: SessionListRow[] = [];
    for (const raw of change.rows) {
      const normalized = normalizeRow(raw);
      if (normalized) normalizedRows.push(normalized);
    }
    const rows = Object.freeze(normalizedRows);

    const existing = this.questionViews.get(change.id);
    if (existing) {
      for (const key of existing.keys()) this.registry.detach(key, existing);
    }
    const view = existing ?? new IncrementalOrderedView(this, "question", change.id);
    const nextKeys: string[] = [];
    const seen = new Set<string>();
    for (const row of rows) {
      const key = keyOf(row);
      this.registry.rows.set(key, row);
      if (!seen.has(key)) {
        seen.add(key);
        nextKeys.push(key);
      }
    }
    view.replaceAll(nextKeys);
    for (const key of nextKeys) {
      this.registry.attach(key, view);
      this.registry.notifyOthersUpdated(key, view, touched);
    }
    this.questionViews.set(change.id, view);
    this.dirtyQuestions.add(change.id);
    this.questions.set(change.id, {
      id: change.id,
      kind: question.kind,
      rows,
      hasBefore: change.hasBefore,
      hasAfter: change.hasAfter,
      coldUnread: change.coldUnread,
      deeper: change.deeper,
      missing: change.missing,
      unknown: change.unknown,
      state: change.complete ? "complete" : "pending",
      complete: change.complete,
    });
    this.changed = true;
  }

  settle(): SessionListSnapshot | null {
    if (!this.changed) return null;
    this.snapshot = this.build();
    this.changed = false;
    return this.snapshot;
  }

  close(): void {
    for (const view of this.slots.values()) {
      for (const key of view.keys()) this.registry.detach(key, view);
      view.clear();
    }
    this.slots.clear();
    this.slotComplete.clear();
    for (const view of this.questionViews.values()) {
      for (const key of view.keys()) this.registry.detach(key, view);
      view.clear();
    }
    this.questions.clear();
    this.questionOrder.clear();
    this.questionViews.clear();
    this.origins.clear();
    this.pendingPages.clear();
    this.error = undefined;
    this.dirtyAll = true;
    this.snapshot = this.build();
    this.changed = false;
  }

  private build(): SessionListSnapshot {
    // Readers can keep their derived values when a publication changes only another collection.
    const rebuildSlots = this.dirtyAll || this.dirtySlots.size > 0;
    const slots = rebuildSlots ? new Map(this.dirtyAll ? undefined : this.snapshot.slots) : undefined;
    const slotComplete = rebuildSlots ? new Map(this.dirtyAll ? undefined : this.snapshot.slotComplete) : undefined;
    if (slots && slotComplete) {
      const slotNames = this.dirtyAll ? this.slots.keys() : this.dirtySlots;
      for (const name of slotNames) {
        const view = this.slots.get(name);
        if (!view) {
          slots.delete(name);
          slotComplete.delete(name);
          continue;
        }
        slots.set(name, view.settle(this.registry.rows));
        slotComplete.set(name, this.slotComplete.get(name) ?? false);
      }
    }
    const rebuildQuestions = this.dirtyAll || this.dirtyQuestions.size > 0;
    const questions = rebuildQuestions ? new Map(this.dirtyAll ? undefined : this.snapshot.questions) : undefined;
    if (questions) {
      const questionIds = this.dirtyAll ? this.questions.keys() : this.dirtyQuestions;
      for (const id of questionIds) {
        const question = this.questions.get(id);
        if (!question) {
          questions.delete(id);
          continue;
        }
        const view = this.questionViews.get(id);
        questions.set(id, {
          ...question,
          rows: view ? view.settle(this.registry.rows) : EMPTY_ROWS,
        });
      }
    }
    const origins = this.dirtyAll || this.dirtyOrigins ? new Map(this.origins) : this.snapshot.origins;
    this.dirtyAll = false;
    this.dirtySlots.clear();
    this.dirtyQuestions.clear();
    this.dirtyOrigins = false;
    return {
      sid: this.sid,
      slots: slots ?? this.snapshot.slots,
      slotComplete: slotComplete ?? this.snapshot.slotComplete,
      questions: questions ?? this.snapshot.questions,
      origins,
      ready: this.ready,
      ...(this.off ? { off: this.off } : {}),
      ...(this.error ? { error: this.error } : {}),
    };
  }
}

type Listener = (snapshot: SessionListSnapshot) => void;

export class SessionListStore {
  private sids = new Map<string, SidList>();
  private listeners = new Map<string, Set<Listener>>();
  private rows = new Map<string, SessionListRow>();
  /** DBSP reverse-membership index: row key -> single view (inline) or Set of views holding it. */
  private rowViews = new Map<string, IncrementalOrderedView | Set<IncrementalOrderedView>>();
  private questionOrder = 0;

  private readonly registry: RowRegistry = {
    rows: this.rows,
    attach: (key, view) => {
      const existing = this.rowViews.get(key);
      if (!existing) {
        this.rowViews.set(key, view);
        return;
      }
      if (existing === view) return;
      if (existing instanceof Set) {
        existing.add(view);
      } else {
        this.rowViews.set(key, new Set([existing, view]));
      }
    },
    detach: (key, view) => {
      const existing = this.rowViews.get(key);
      if (!existing) return;
      if (existing === view) {
        this.rowViews.delete(key);
        this.rows.delete(key);
        return;
      }
      if (existing instanceof Set) {
        existing.delete(view);
        if (existing.size === 0) {
          this.rowViews.delete(key);
          this.rows.delete(key);
        } else if (existing.size === 1) {
          const only = existing.values().next().value as IncrementalOrderedView;
          this.rowViews.set(key, only);
        }
      }
    },
    notifyOthersUpdated: (key, source, touched) => {
      const existing = this.rowViews.get(key);
      if (!existing || existing === source) return;
      if (existing instanceof Set) {
        for (const view of existing) {
          if (view === source) continue;
          view.markUpdated(key);
          view.owner.markViewDirty(view);
          touched?.add(view.owner.sid);
        }
      } else {
        existing.markUpdated(key);
        existing.owner.markViewDirty(existing);
        touched?.add(existing.owner.sid);
      }
    },
  };

  open(sid: string): void {
    if (!this.sids.has(sid)) this.sids.set(sid, new SidList(sid, this.registry, () => ++this.questionOrder));
  }

  close(sid: string): void {
    this.sids.get(sid)?.close();
    this.sids.delete(sid);
    this.listeners.delete(sid);
  }

  has(sid: string): boolean {
    return this.sids.has(sid);
  }

  snapshot(sid: string): SessionListSnapshot | undefined {
    return this.sids.get(sid)?.current;
  }

  questionAsked(sid: string, id: string, kind: string): void {
    const list = this.sids.get(sid);
    if (!list) throw new Error("list.sid");
    list.questionAsked(id, kind);
  }

  renameQuestion(sid: string, from: string, to: string): void {
    this.sids.get(sid)?.renameQuestion(from, to);
  }

  closeQuestion(sid: string, id: string): boolean {
    const list = this.sids.get(sid);
    if (!list) return false;
    return list.closeQuestion(id);
  }

  apply(change: SessionListChange): readonly string[] {
    if (change.sid) {
      const list = this.sids.get(change.sid);
      if (!list) return [];
      const touched = new Set([change.sid]);
      list.apply(change, touched);
      return [...touched];
    }
    const touched: string[] = [];
    for (const [sid, list] of this.sids) {
      list.apply(change);
      touched.push(sid);
    }
    return touched;
  }

  commit(sid: string): void {
    const list = this.sids.get(sid);
    const snapshot = list?.settle();
    if (!snapshot) return;
    for (const listener of this.listeners.get(sid) ?? []) listener(snapshot);
  }

  subscribe(sid: string, listener: Listener): () => void {
    const listeners = this.listeners.get(sid) ?? new Set<Listener>();
    listeners.add(listener);
    this.listeners.set(sid, listeners);
    const snapshot = this.snapshot(sid);
    if (snapshot?.ready) listener(snapshot);
    return () => listeners.delete(listener);
  }
}

/** One row map and holder table per document, shared by all session-list hosts. */
export const documentSessionListStore = new SessionListStore();

export function parseSessionListChange(value: unknown): SessionListChange | null {
  let parsed = value;
  if (typeof value === "string") {
    try {
      parsed = JSON.parse(value);
    } catch {
      return null;
    }
  }
  if (!parsed || typeof parsed !== "object" || typeof (parsed as { kind?: unknown }).kind !== "string") return null;
  const change = parsed as Record<string, unknown>;
  const kind = change.kind;
  if (kind !== "rows" && kind !== "page" && kind !== "on" && kind !== "origin" && kind !== "off" && kind !== "error")
    return null;
  if (kind !== "off" && typeof change.sid !== "string") return null;
  if (kind === "rows") {
    if (
      typeof change.slot !== "string" ||
      !Array.isArray(change.upserts) ||
      !Array.isArray(change.remove) ||
      typeof change.complete !== "boolean"
    )
      return null;
  }
  if (kind === "page") {
    if (
      typeof change.id !== "string" ||
      !Array.isArray(change.rows) ||
      typeof change.hasBefore !== "boolean" ||
      typeof change.hasAfter !== "boolean" ||
      typeof change.complete !== "boolean"
    )
      return null;
  }
  if (kind === "origin" && (typeof change.origin !== "string" || typeof change.state !== "string")) return null;
  if ((kind === "off" || kind === "error") && typeof change.code !== "string") return null;
  return change as SessionListChange;
}

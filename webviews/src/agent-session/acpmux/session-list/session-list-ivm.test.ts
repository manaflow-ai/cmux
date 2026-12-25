import { expect, test } from "bun:test";
import {
  LIST_MAX_QUESTIONS,
  LIST_MAX_ROWS,
  SessionListStore,
  sessionListOrder,
  type SessionListChange,
  type SessionListKey,
  type SessionListOrigin,
  type SessionListQuestion,
  type SessionListRow,
  type SessionListSnapshot,
} from "./store";

/** Deterministic PRNG (Mulberry32) so differential oracle failures are 100% reproducible. */
function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const keyOf = (row: SessionListRow): string =>
  `${typeof row.origin === "string" ? row.origin : "local"}\u0000${row.sessionId}`;
const refOf = (ref: SessionListKey): string => `${ref.origin}\u0000${ref.chatId}`;

function normalizeRow(value: SessionListRow): SessionListRow | null {
  const id =
    typeof value.sessionId === "string" && value.sessionId
      ? value.sessionId
      : typeof value.chatId === "string" && value.chatId
        ? value.chatId
        : undefined;
  return id ? (typeof value.sessionId === "string" ? value : { ...value, sessionId: id }) : null;
}

function compareOrder(a: [number, string, string], b: [number, string, string]): number {
  return b[0] - a[0] || a[1].localeCompare(b[1]) || a[2].localeCompare(b[2]);
}

type NaiveSid = {
  sid: string;
  slots: Map<string, Map<string, undefined>>;
  slotComplete: Map<string, boolean>;
  questions: Map<string, SessionListQuestion>;
  questionOrder: Map<string, number>;
  questionRows: Map<string, Set<string>>;
  pendingPages: Map<string, Extract<SessionListChange, { kind: "page" }>>;
  origins: Map<string, SessionListOrigin>;
  ready: boolean;
  off?: string;
  error?: string;
  changed: boolean;
  snapshot: SessionListSnapshot;
};

/** Full-recompute reference oracle implementing the exact naive O(N log N) specification. */
class NaiveSessionListOracle {
  sids = new Map<string, NaiveSid>();
  rows = new Map<string, SessionListRow>();
  holders = new Map<string, number>();
  questionOrder = 0;

  open(sid: string): void {
    if (this.sids.has(sid)) return;
    const state: NaiveSid = {
      sid,
      slots: new Map(),
      slotComplete: new Map(),
      questions: new Map(),
      questionOrder: new Map(),
      questionRows: new Map(),
      pendingPages: new Map(),
      origins: new Map(),
      ready: false,
      changed: false,
      snapshot: {
        sid,
        slots: new Map(),
        slotComplete: new Map(),
        questions: new Map(),
        origins: new Map(),
        ready: false,
      },
    };
    state.snapshot = this.rebuild(state);
    this.sids.set(sid, state);
  }

  close(sid: string): void {
    const state = this.sids.get(sid);
    if (!state) return;
    for (const slot of state.slots.values()) this.releaseKeys(slot.keys());
    for (const qRows of state.questionRows.values()) this.releaseKeys(qRows);
    this.sids.delete(sid);
  }

  questionAsked(sid: string, id: string, kind: string): void {
    const state = this.sids.get(sid);
    if (!state) throw new Error("list.sid");
    const active = [...state.questions.values()].filter((q) => q.state === "pending").length;
    if (active >= LIST_MAX_QUESTIONS) throw new Error("list.busy");
    if (state.questions.size >= LIST_MAX_QUESTIONS) {
      const evict = [...state.questionOrder.entries()]
        .filter(([qId]) => state.questions.get(qId)?.state !== "pending")
        .sort((a, b) => a[1] - b[1])[0]?.[0];
      if (evict) {
        this.releaseQuestionRows(state, evict);
        state.questions.delete(evict);
        state.questionOrder.delete(evict);
      }
    }
    state.questions.set(id, {
      id,
      kind,
      rows: Object.freeze([]),
      hasBefore: false,
      hasAfter: false,
      complete: false,
      state: "pending",
      coldUnread: false,
      deeper: Object.freeze([]),
      missing: Object.freeze([]),
      unknown: Object.freeze([]),
    });
    state.questionOrder.set(id, ++this.questionOrder);
  }

  renameQuestion(sid: string, from: string, to: string): void {
    const state = this.sids.get(sid);
    if (!state || from === to) return;
    const question = state.questions.get(from);
    if (question) {
      state.questions.delete(from);
      state.questionOrder.set(to, state.questionOrder.get(from) ?? ++this.questionOrder);
      state.questionOrder.delete(from);
      state.questions.set(to, { ...question, id: to });
      const existingRows = state.questionRows.get(from);
      if (existingRows) {
        state.questionRows.delete(from);
        state.questionRows.set(to, existingRows);
      }
    }
    const pending = state.pendingPages.get(from) ?? state.pendingPages.get(to);
    if (pending) {
      state.pendingPages.delete(from);
      state.pendingPages.delete(to);
      this.applyPage(state, { ...pending, id: to });
    }
  }

  closeQuestion(sid: string, id: string): boolean {
    const state = this.sids.get(sid);
    if (!state) return false;
    const question = state.questions.get(id);
    if (!question) return false;
    this.releaseQuestionRows(state, id);
    if (question.state === "pending") {
      state.questions.set(id, { ...question, state: "closed", complete: false });
    } else {
      state.questions.delete(id);
      state.questionOrder.delete(id);
    }
    state.changed = true;
    return true;
  }

  apply(change: SessionListChange): void {
    if (change.sid) {
      const state = this.sids.get(change.sid);
      if (!state) return;
      this.applyOne(state, change);
      if (change.kind === "rows" || change.kind === "page") {
        const upsertedKeys =
          change.kind === "rows"
            ? change.upserts
                .map(normalizeRow)
                .filter((row): row is SessionListRow => row !== null)
                .map(keyOf)
            : change.rows
                .map(normalizeRow)
                .filter((row): row is SessionListRow => row !== null)
                .map(keyOf);
        for (const [otherSid, other] of this.sids) {
          if (otherSid === change.sid) continue;
          const touchesOther = upsertedKeys.some(
            (key) =>
              [...other.slots.values()].some((slot) => slot.has(key)) ||
              [...other.questionRows.values()].some((set) => set.has(key)),
          );
          if (touchesOther) other.changed = true;
        }
      }
      return;
    }
    for (const state of this.sids.values()) this.applyOne(state, change);
  }

  commitAll(): void {
    for (const state of this.sids.values()) {
      if (!state.changed) continue;
      state.snapshot = this.rebuild(state);
      state.changed = false;
    }
  }

  snapshot(sid: string): SessionListSnapshot | undefined {
    return this.sids.get(sid)?.snapshot;
  }

  private releaseKeys(keys: Iterable<string>): void {
    for (const key of keys) {
      const count = (this.holders.get(key) ?? 1) - 1;
      if (count > 0) this.holders.set(key, count);
      else {
        this.holders.delete(key);
        this.rows.delete(key);
      }
    }
  }

  private releaseQuestionRows(state: NaiveSid, id: string): void {
    const keys = state.questionRows.get(id);
    if (!keys) return;
    this.releaseKeys(keys);
    state.questionRows.delete(id);
  }

  private applyOne(state: NaiveSid, change: SessionListChange): void {
    switch (change.kind) {
      case "rows": {
        const slot = state.slots.get(change.slot) ?? new Map<string, undefined>();
        const removals = change.remove.map(refOf).filter((key) => slot.has(key));
        const additions = change.upserts
          .map(normalizeRow)
          .filter((row): row is SessionListRow => row !== null)
          .map(keyOf)
          .filter((key) => !slot.has(key));
        if (change.slot !== "live" && slot.size - removals.length + additions.length > LIST_MAX_ROWS) {
          state.error = "list.rows";
          state.changed = true;
          return;
        }
        for (const key of removals) {
          if (slot.delete(key)) this.releaseKeys([key]);
        }
        for (const raw of change.upserts) {
          const row = normalizeRow(raw);
          if (!row) continue;
          const key = keyOf(row);
          this.rows.set(key, row);
          if (!slot.has(key)) {
            slot.set(key, undefined);
            this.holders.set(key, (this.holders.get(key) ?? 0) + 1);
          }
        }
        state.slots.set(change.slot, slot);
        state.slotComplete.set(change.slot, change.complete);
        state.ready = true;
        state.changed = true;
        return;
      }
      case "page": {
        if (change.rows.length > LIST_MAX_ROWS) {
          state.error = "list.rows";
          state.changed = true;
          return;
        }
        if (!state.questions.has(change.id)) {
          if (state.pendingPages.size >= LIST_MAX_QUESTIONS) {
            const oldest = state.pendingPages.keys().next().value;
            if (oldest) state.pendingPages.delete(oldest);
          }
          state.pendingPages.set(change.id, change);
          return;
        }
        this.applyPage(state, change);
        return;
      }
      case "origin":
        state.origins.set(change.origin, { origin: change.origin, state: change.state });
        state.changed = true;
        return;
      case "on":
        state.off = undefined;
        state.changed = true;
        return;
      case "off":
        state.off = change.code;
        state.changed = true;
        return;
      case "error":
        if (change.id) {
          const question = state.questions.get(change.id);
          if (question) {
            state.questions.set(change.id, { ...question, state: "failed", complete: false, error: change.code });
            state.changed = true;
          }
        }
    }
  }

  private applyPage(state: NaiveSid, change: Extract<SessionListChange, { kind: "page" }>): void {
    const question = state.questions.get(change.id);
    if (!question) return;
    const rows = Object.freeze(
      change.rows.flatMap((row) => {
        const normalized = normalizeRow(row);
        return normalized ? [normalized] : [];
      }),
    );
    this.releaseQuestionRows(state, change.id);
    const keys = new Set<string>();
    for (const row of rows) {
      const key = keyOf(row);
      this.rows.set(key, row);
      if (!keys.has(key)) {
        keys.add(key);
        this.holders.set(key, (this.holders.get(key) ?? 0) + 1);
      }
    }
    state.questionRows.set(change.id, keys);
    state.questions.set(change.id, {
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
    state.changed = true;
  }

  private projectRows(keys: Iterable<string>): readonly SessionListRow[] {
    const entries: { row: SessionListRow; order: ReturnType<typeof sessionListOrder> }[] = [];
    for (const key of keys) {
      const row = this.rows.get(key);
      if (row) entries.push({ row, order: sessionListOrder(row) });
    }
    entries.sort((a, b) => compareOrder(a.order, b.order));
    return Object.freeze(entries.map(({ row }) => row));
  }

  private rebuild(state: NaiveSid): SessionListSnapshot {
    const slots = new Map<string, readonly SessionListRow[]>();
    const slotComplete = new Map<string, boolean>();
    for (const [name, keys] of state.slots) {
      slots.set(name, this.projectRows(keys.keys()));
      slotComplete.set(name, state.slotComplete.get(name) ?? false);
    }
    const questions = new Map<string, SessionListQuestion>();
    for (const [id, question] of state.questions) {
      questions.set(id, {
        ...question,
        rows: this.projectRows(state.questionRows.get(id) ?? []),
      });
    }
    return {
      sid: state.sid,
      slots,
      slotComplete,
      questions,
      origins: new Map(state.origins),
      ready: state.ready,
      ...(state.off ? { off: state.off } : {}),
      ...(state.error ? { error: state.error } : {}),
    };
  }
}

function assertSnapshotsEqual(actual: SessionListSnapshot, expected: SessionListSnapshot, step: number): void {
  expect(actual.sid).toBe(expected.sid);
  expect(actual.ready).toBe(expected.ready);
  expect(actual.off).toBe(expected.off);
  expect(actual.error).toBe(expected.error);

  expect([...actual.slots.keys()].sort()).toEqual([...expected.slots.keys()].sort());
  for (const [slotName, expectedRows] of expected.slots) {
    const actualRows = actual.slots.get(slotName);
    expect(actualRows).toBeDefined();
    expect(Object.isFrozen(actualRows)).toBe(true);
    expect(actualRows!.length).toBe(expectedRows.length);
    for (let i = 0; i < expectedRows.length; i += 1) {
      if (actualRows![i] !== expectedRows[i]) {
        throw new Error(
          `Step ${step} slot ${slotName} mismatch at index ${i}: actual=${JSON.stringify(actualRows![i])} expected=${JSON.stringify(expectedRows[i])}`,
        );
      }
    }
    expect(actual.slotComplete.get(slotName)).toBe(expected.slotComplete.get(slotName));
  }

  expect([...actual.questions.keys()].sort()).toEqual([...expected.questions.keys()].sort());
  for (const [qId, expectedQ] of expected.questions) {
    const actualQ = actual.questions.get(qId);
    expect(actualQ).toBeDefined();
    expect(actualQ!.state).toBe(expectedQ.state);
    expect(actualQ!.complete).toBe(expectedQ.complete);
    expect(actualQ!.error).toBe(expectedQ.error);
    expect(Object.isFrozen(actualQ!.rows)).toBe(true);
    expect(actualQ!.rows.length).toBe(expectedQ.rows.length);
    for (let i = 0; i < expectedQ.rows.length; i += 1) {
      if (actualQ!.rows[i] !== expectedQ.rows[i]) {
        throw new Error(
          `Step ${step} question ${qId} mismatch at index ${i}: actual=${JSON.stringify(actualQ!.rows[i])} expected=${JSON.stringify(expectedQ.rows[i])}`,
        );
      }
    }
  }

  expect([...actual.origins.entries()]).toEqual([...expected.origins.entries()]);
}

test("10,000-op randomized differential oracle proves incremental view === naive full recompute at every step", () => {
  const rng = mulberry32(0xc0ffee42);
  const store = new SessionListStore();
  const oracle = new NaiveSessionListOracle();
  const sidPool = ["s.main", "s.sidebar", "s.drawer", "s.secondary"];
  const origins = ["local", "peer-alpha", "peer-beta", "peer-é"];
  const slots = ["live", "all", "pinned"];
  const statuses = ["idle", "running", "waiting", "closed"];
  const openSids = new Set<string>();
  const sidQuestions = new Map<string, string[]>();
  let nextQuestionId = 0;
  let clock = 1_000;

  const pick = <T>(items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;
  const makeRow = (idNum: number, forceActivity?: number, forceTieChatId?: boolean): SessionListRow => {
    const origin = origins[idNum % origins.length]!;
    const sessionId = `chat-${idNum}`;
    const useLastActivity = rng() < 0.15;
    const activity = forceActivity ?? Math.floor(rng() * 600);
    const status = pick(statuses);
    const row: SessionListRow = {
      sessionId,
      origin,
      status,
      unread: rng() < 0.3,
      title: `Session ${idNum} @${++clock}`,
      ...(forceTieChatId ? { chatId: `tied-${idNum % 7}` } : {}),
    };
    if (useLastActivity) row.lastActivity = activity;
    else row.updatedMs = activity;
    return row;
  };

  for (const sid of ["s.main", "s.sidebar"]) {
    store.open(sid);
    oracle.open(sid);
    openSids.add(sid);
    sidQuestions.set(sid, []);
  }

  const TOTAL_OPS = 10_000;
  for (let step = 0; step < TOTAL_OPS; step += 1) {
    const op = rng();
    const activeSidList = [...openSids];
    const sid = activeSidList.length > 0 ? pick(activeSidList) : sidPool[0]!;

    if (activeSidList.length === 0 || op < 0.015) {
      // Open or reconnect a sid.
      const target = pick(sidPool);
      if (openSids.has(target)) {
        store.close(target);
        oracle.close(target);
        openSids.delete(target);
        sidQuestions.delete(target);
      } else {
        store.open(target);
        oracle.open(target);
        openSids.add(target);
        sidQuestions.set(target, []);
      }
    } else if (op < 0.42) {
      // Single-row upsert: status/title/unread flip (same timestamp) or timestamp bump/drop.
      const slot = rng() < 0.7 ? "live" : pick(slots);
      const idNum = Math.floor(rng() * 320);
      const existing = oracle.rows.get(`${origins[idNum % origins.length]}\u0000chat-${idNum}`);
      const keepRank = existing !== undefined && rng() < 0.5;
      const row = keepRank
        ? {
            ...existing,
            status: pick(statuses),
            unread: !existing.unread,
            title: `Tick ${step}`,
          }
        : makeRow(idNum, rng() < 0.2 ? 500 : undefined, rng() < 0.15);
      const change: SessionListChange = {
        kind: "rows",
        sid,
        slot,
        upserts: [row],
        remove: [],
        complete: rng() < 0.85,
      };
      const touched = store.apply(change);
      oracle.apply(change);
      // Coalesce multiple applies before commit ~25% of the time.
      if (rng() >= 0.25) {
        for (const t of touched) store.commit(t);
        oracle.commitAll();
      }
    } else if (op < 0.62) {
      // Single or small-batch remove (+ optional simultaneous re-upsert of same key).
      const slot = rng() < 0.65 ? "live" : pick(slots);
      const count = 1 + Math.floor(rng() * 5);
      const remove: SessionListKey[] = [];
      const upserts: SessionListRow[] = [];
      for (let i = 0; i < count; i += 1) {
        const idNum = Math.floor(rng() * 320);
        remove.push({ origin: origins[idNum % origins.length]!, chatId: `chat-${idNum}` });
        if (rng() < 0.2) upserts.push(makeRow(idNum, 500, rng() < 0.3));
      }
      const change: SessionListChange = { kind: "rows", sid, slot, upserts, remove, complete: true };
      const touched = store.apply(change);
      oracle.apply(change);
      if (rng() >= 0.2) {
        for (const t of touched) store.commit(t);
        oracle.commitAll();
      }
    } else if (op < 0.74) {
      // Small-batch mixed upsert+remove delta (2..12 items -> triggers two-pointer DBSP merge).
      const slot = rng() < 0.8 ? "live" : pick(slots);
      const upsertCount = 2 + Math.floor(rng() * 10);
      const removeCount = Math.floor(rng() * 4);
      const upserts: SessionListRow[] = [];
      const remove: SessionListKey[] = [];
      for (let i = 0; i < upsertCount; i += 1) {
        upserts.push(makeRow(Math.floor(rng() * 320), undefined, rng() < 0.1));
      }
      for (let i = 0; i < removeCount; i += 1) {
        const idNum = Math.floor(rng() * 320);
        remove.push({ origin: origins[idNum % origins.length]!, chatId: `chat-${idNum}` });
      }
      const change: SessionListChange = { kind: "rows", sid, slot, upserts, remove, complete: rng() < 0.7 };
      const touched = store.apply(change);
      oracle.apply(change);
      for (const t of touched) store.commit(t);
      oracle.commitAll();
    } else if (op < 0.8) {
      // Bulk update (> N/8 -> triggers bulk fallback path).
      const bulkCount = 25 + Math.floor(rng() * 50);
      const upserts: SessionListRow[] = [];
      for (let i = 0; i < bulkCount; i += 1) {
        upserts.push(makeRow(Math.floor(rng() * 320)));
      }
      const change: SessionListChange = { kind: "rows", sid, slot: "live", upserts, remove: [], complete: true };
      const touched = store.apply(change);
      oracle.apply(change);
      for (const t of touched) store.commit(t);
      oracle.commitAll();
    } else if (op < 0.9) {
      // Question lifecycle: ask, page, rename, close.
      const qList = sidQuestions.get(sid)!;
      const sub = rng();
      if (sub < 0.35) {
        const qId = `q-${++nextQuestionId}`;
        try {
          store.questionAsked(sid, qId, "family");
          oracle.questionAsked(sid, qId, "family");
          qList.push(qId);
        } catch {
          // Expected list.busy when LIST_MAX_QUESTIONS pending questions exist.
        }
      } else if (sub < 0.75 && qList.length > 0) {
        const qId = pick(qList);
        const rows = Array.from({ length: 1 + Math.floor(rng() * 6) }, () => makeRow(Math.floor(rng() * 320)));
        const change: SessionListChange = {
          kind: "page",
          sid,
          id: qId,
          rows,
          hasBefore: false,
          hasAfter: rng() < 0.5,
          complete: rng() < 0.7,
          coldUnread: rng() < 0.2,
          deeper: [],
          missing: [],
          unknown: [],
        };
        const touched = store.apply(change);
        oracle.apply(change);
        for (const t of touched) store.commit(t);
        oracle.commitAll();
      } else if (sub < 0.88 && qList.length > 0) {
        const idx = Math.floor(rng() * qList.length);
        const from = qList[idx]!;
        const to = `q-r-${++nextQuestionId}`;
        store.renameQuestion(sid, from, to);
        oracle.renameQuestion(sid, from, to);
        qList[idx] = to;
      } else if (qList.length > 0) {
        const idx = Math.floor(rng() * qList.length);
        const qId = qList.splice(idx, 1)[0]!;
        store.closeQuestion(sid, qId);
        oracle.closeQuestion(sid, qId);
        store.commit(sid);
        oracle.commitAll();
      }
    } else if (op < 0.96) {
      // Origin, on, off changes.
      const change: SessionListChange =
        rng() < 0.5
          ? { kind: "origin", sid, origin: pick(origins), state: pick(["ready", "syncing", "offline"]) }
          : rng() < 0.5
            ? { kind: "off", sid: rng() < 0.7 ? sid : undefined, code: "lost" }
            : { kind: "on", sid };
      const touched = store.apply(change);
      oracle.apply(change);
      for (const t of touched) store.commit(t);
      oracle.commitAll();
    } else {
      // Flush all pending coalesced changes across all open sids.
      for (const openSid of openSids) store.commit(openSid);
      oracle.commitAll();
    }

    // Flush and verify bit-for-bit equality after every single step.
    for (const openSid of openSids) store.commit(openSid);
    oracle.commitAll();
    for (const openSid of openSids) {
      assertSnapshotsEqual(store.snapshot(openSid)!, oracle.snapshot(openSid)!, step);
    }

    // Verify zero memory leaks in internal row and reverse-index maps every 250 steps.
    if (step % 250 === 0) {
      const storeRows = (store as unknown as { rows: Map<string, SessionListRow> }).rows;
      const storeReverse = (store as unknown as { rowViews: Map<string, Set<unknown>> }).rowViews;
      expect(storeRows.size).toBe(oracle.rows.size);
      expect(storeReverse.size).toBe(oracle.rows.size);
    }
  }

  // Closing all sids must reclaim 100% of rows and reverse-index entries (zero leaks).
  for (const sid of [...openSids]) {
    store.close(sid);
    oracle.close(sid);
  }
  const storeRows = (store as unknown as { rows: Map<string, SessionListRow> }).rows;
  const storeReverse = (store as unknown as { rowViews: Map<string, Set<unknown>> }).rowViews;
  expect(storeRows.size).toBe(0);
  expect(storeReverse.size).toBe(0);
});

test("single-row update and removal in a 2,000-row live slot read only the touched row's order key", () => {
  let reads = 0;
  const count = 2_000;
  const makeCountedRow = (index: number, updatedMs: number, title: string): SessionListRow => ({
    sessionId: `live-${index}`,
    title,
    get updatedMs() {
      reads += 1;
      return updatedMs;
    },
  });

  const store = new SessionListStore();
  const sid = "s.live-ivm";
  store.open(sid);
  const initial = Array.from({ length: count }, (_, i) => makeCountedRow(i, (i * 97) % count, `t-${i}`));
  store.apply({ kind: "rows", sid, slot: "live", upserts: initial, remove: [], complete: true });
  store.commit(sid);
  expect(reads).toBe(count * 2);

  // 1) Status/title update with unchanged updatedMs: only the 1 touched row is read (2 getter calls, not 4,000).
  reads = 0;
  store.apply({
    kind: "rows",
    sid,
    slot: "live",
    upserts: [makeCountedRow(42, (42 * 97) % count, "updated-status")],
    remove: [],
    complete: true,
  });
  store.commit(sid);
  expect(reads).toBe(2);
  expect(
    store
      .snapshot(sid)!
      .slots.get("live")!
      .find((r) => r.sessionId === "live-42")?.title,
  ).toBe("updated-status");

  // 2) Timestamp bump moving a bottom row to the very top: still only 2 getter reads.
  reads = 0;
  store.apply({
    kind: "rows",
    sid,
    slot: "live",
    upserts: [makeCountedRow(0, count + 100, "bumped-to-top")],
    remove: [],
    complete: true,
  });
  store.commit(sid);
  expect(reads).toBe(2);
  expect(store.snapshot(sid)!.slots.get("live")![0]!.sessionId).toBe("live-0");

  // 3) Single-row removal: 0 getter reads on remaining 1,999 rows.
  reads = 0;
  store.apply({
    kind: "rows",
    sid,
    slot: "live",
    upserts: [],
    remove: [{ origin: "local", chatId: "live-0" }],
    complete: true,
  });
  store.commit(sid);
  expect(reads).toBe(0);
  expect(store.snapshot(sid)!.slots.get("live")!.length).toBe(count - 1);

  // 4) Algebraic cancellation (+1 then -1 before commit) on a brand-new row: 0 getter reads!
  reads = 0;
  store.apply({
    kind: "rows",
    sid,
    slot: "live",
    upserts: [makeCountedRow(99_999, count + 999, "transient")],
    remove: [],
    complete: true,
  });
  store.apply({
    kind: "rows",
    sid,
    slot: "live",
    upserts: [],
    remove: [{ origin: "local", chatId: "live-99999" }],
    complete: true,
  });
  store.commit(sid);
  expect(reads).toBe(0);
  expect(store.snapshot(sid)!.slots.get("live")!.length).toBe(count - 1);

  store.close(sid);
});

test("non-finite activity timestamps fall back cleanly and match naive order", () => {
  const store = new SessionListStore();
  const oracle = new NaiveSessionListOracle();
  const sid = "s.nan";
  store.open(sid);
  oracle.open(sid);
  const initial: SessionListChange = {
    kind: "rows",
    sid,
    slot: "live",
    upserts: [
      { sessionId: "a", updatedMs: 10 },
      { sessionId: "b", updatedMs: Number.NaN },
      { sessionId: "c", updatedMs: 20 },
    ],
    remove: [],
    complete: true,
  };
  store.apply(initial);
  oracle.apply(initial);
  store.commit(sid);
  oracle.commitAll();
  assertSnapshotsEqual(store.snapshot(sid)!, oracle.snapshot(sid)!, 0);

  const repaired: SessionListChange = {
    kind: "rows",
    sid,
    slot: "live",
    upserts: [{ sessionId: "b", updatedMs: 30 }],
    remove: [],
    complete: true,
  };
  store.apply(repaired);
  oracle.apply(repaired);
  store.commit(sid);
  oracle.commitAll();
  assertSnapshotsEqual(store.snapshot(sid)!, oracle.snapshot(sid)!, 1);
  expect(
    store
      .snapshot(sid)!
      .slots.get("live")!
      .map((r) => r.sessionId),
  ).toEqual(["b", "c", "a"]);
  store.close(sid);
  oracle.close(sid);
});

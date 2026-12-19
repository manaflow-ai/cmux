import type { ChatEvent, MachineInfo, RuntimeKind, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { SqlDb } from "./sql.ts";

export class WorkspaceAuthorizationError extends Error {
  readonly code = "workspace_unauthorized";
  constructor(message: string) {
    super(message);
    this.name = "WorkspaceAuthorizationError";
  }
}

export class WorkspaceConflictError extends Error {
  readonly code = "workspace_conflict";
  constructor(message: string) {
    super(message);
    this.name = "WorkspaceConflictError";
  }
}

export class WorkspaceTombstonedError extends Error {
  readonly code = "workspace_tombstoned";
  constructor(message: string) {
    super(message);
    this.name = "WorkspaceTombstonedError";
  }
}

export type ThreadRuntimeRecord = {
  threadId: string;
  runtimeKind: RuntimeKind;
  machineId: string | null;
  workspaceId: string | null;
  scope: string | null;
  epoch: number;
  generation: number;
  sourceWorkspace: string | null;
  sourceSnapshot: string | null;
  tombstoned: boolean;
  updatedAt: number;
};

export type PutThreadRuntimeInput = {
  threadId: string;
  runtimeKind: RuntimeKind;
  machineId?: string | null;
  workspaceId?: string | null;
  scope?: string | null;
  epoch?: number;
  generation?: number;
  sourceWorkspace?: string | null;
  sourceSnapshot?: string | null;
  tombstoned?: boolean;
  updatedAt?: number;
};

export type ThreadCreateKeyRecord = {
  scope: string;
  clientRef: string;
  requestDigest: string;
  threadId: string;
  createdAt: number;
};

export type ClaimCreateKeyInput = {
  scope: string;
  clientRef: string;
  requestDigest: string;
  threadId: string;
  createdAt?: number;
};

export type ClaimCreateKeyResult =
  | { status: "created"; record: ThreadCreateKeyRecord }
  | { status: "existing"; record: ThreadCreateKeyRecord };

export type OperationIntentStatus = "admitted" | "cancelled" | "published" | "detached";

export type OperationIntentRecord = {
  threadId: string;
  opId: string;
  requestDigest: string;
  epoch: number;
  baseGeneration: number;
  sourceWorkspace: string;
  sourceSnapshot: string;
  candidateForkId: string | null;
  status: OperationIntentStatus;
  eventSeq: number | null;
  createdAt: number;
  updatedAt: number;
};

export type AdmitOperationIntentInput = {
  threadId: string;
  opId: string;
  requestDigest: string;
  epoch: number;
  baseGeneration: number;
  sourceWorkspace: string;
  sourceSnapshot: string;
  candidateForkId?: string | null;
  createdAt?: number;
};

export type OperationReceipt = {
  threadId: string;
  opId: string;
  requestDigest: string;
  eventSeq: number;
  generation: number;
  workspaceId: string;
  snapshotId: string;
  createdAt: number;
};

export type WorkspaceSeal = {
  /** Authenticated owner / build-space scope verified by the broker. */
  scope?: string | null;
  /** Sealed candidate workspace (fork) identifier. */
  workspace: string;
  /** Sealed durable snapshot identifier. */
  snapshot: string;
  /** Source workspace identifier this candidate was forked from. */
  sourceWorkspace: string;
  /** Source snapshot identifier this candidate was forked from. */
  sourceSnapshot: string;
};

export type PublishWorkspaceRevisionRequest = {
  threadId: string;
  opId: string;
  requestDigest: string;
  seal: WorkspaceSeal | null;
  /** Ordered chat event persisted atomically with the workspace head advance. */
  event: ChatEvent;
  /** Timestamp for the event and receipt (defaults to Date.now()). */
  ts?: number;
  /** Expected authenticated scope enforced against both the runtime record and seal. */
  expectedScope?: string | null;
  /** Optional test hook invoked after updating the head and before inserting the event. */
  onBeforeEventInsert?: () => void;
};

export type PublishWorkspaceRevisionResult =
  | {
      status: "published";
      replayed: boolean;
      eventSeq: number;
      generation: number;
      event?: StoredEvent;
      receipt: OperationReceipt;
    }
  | { status: "unconfirmed" }
  | { status: "cancelled" }
  | { status: "detached" }
  | { status: "tombstoned" };

type ThreadRuntimeRow = {
  thread_id: string;
  runtime_kind: RuntimeKind;
  machine_id: string | null;
  workspace_id: string | null;
  scope: string | null;
  epoch: number;
  generation: number;
  source_workspace: string | null;
  source_snapshot: string | null;
  tombstoned: number;
  updated_at: number;
};

type CreateKeyRow = {
  scope: string;
  client_ref: string;
  request_digest: string;
  thread_id: string;
  created_at: number;
};

type OperationIntentRow = {
  thread_id: string;
  op_id: string;
  request_digest: string;
  epoch: number;
  base_generation: number;
  source_workspace: string;
  source_snapshot: string;
  candidate_fork_id: string | null;
  status: OperationIntentStatus;
  event_seq: number | null;
  created_at: number;
  updated_at: number;
};

type OperationReceiptRow = {
  thread_id: string;
  op_id: string;
  request_digest: string;
  event_seq: number;
  generation: number;
  workspace_id: string;
  snapshot_id: string;
  created_at: number;
};

function toThreadRuntime(r: ThreadRuntimeRow): ThreadRuntimeRecord {
  return {
    threadId: r.thread_id,
    runtimeKind: r.runtime_kind,
    machineId: r.machine_id,
    workspaceId: r.workspace_id,
    scope: r.scope,
    epoch: r.epoch,
    generation: r.generation,
    sourceWorkspace: r.source_workspace,
    sourceSnapshot: r.source_snapshot,
    tombstoned: r.tombstoned !== 0,
    updatedAt: r.updated_at,
  };
}

function toCreateKey(r: CreateKeyRow): ThreadCreateKeyRecord {
  return {
    scope: r.scope,
    clientRef: r.client_ref,
    requestDigest: r.request_digest,
    threadId: r.thread_id,
    createdAt: r.created_at,
  };
}

function toOperationIntent(r: OperationIntentRow): OperationIntentRecord {
  return {
    threadId: r.thread_id,
    opId: r.op_id,
    requestDigest: r.request_digest,
    epoch: r.epoch,
    baseGeneration: r.base_generation,
    sourceWorkspace: r.source_workspace,
    sourceSnapshot: r.source_snapshot,
    candidateForkId: r.candidate_fork_id,
    status: r.status,
    eventSeq: r.event_seq,
    createdAt: r.created_at,
    updatedAt: r.updated_at,
  };
}

function toOperationReceipt(r: OperationReceiptRow): OperationReceipt {
  return {
    threadId: r.thread_id,
    opId: r.op_id,
    requestDigest: r.request_digest,
    eventSeq: r.event_seq,
    generation: r.generation,
    workspaceId: r.workspace_id,
    snapshotId: r.snapshot_id,
    createdAt: r.created_at,
  };
}

function hydrateThread(r: { json: string; last: number | null; gen: number | null }): ThreadInfo {
  const t = JSON.parse(r.json) as ThreadInfo;
  if (r.last != null && r.last > t.lastSeq) t.lastSeq = r.last;
  if (r.gen != null && t.runtime?.kind === "workspace" && r.gen > t.runtime.generation) {
    t.runtime = { ...t.runtime, generation: r.gen };
  }
  return t;
}

/**
 * The control plane's core tables (machines, threads, event log, and durable runtime/publication
 * state) on a `SqlDb`: bun:sqlite locally, a Durable Object's SQLite when deployed (one object
 * per team).
 */
export class Store {
  private pendingEvents: { threadId: string; e: StoredEvent }[] = [];
  private flushScheduled = false;

  /**
   * `syncAppend`: write each event before `appendEvent` returns, so an event is in the log
   * before any client sees it. For a runtime that can drop memory between two events (edge),
   * where the per-tick batch could be lost after its events were already sent.
   */
  constructor(
    readonly sql: SqlDb,
    private readonly o: { syncAppend?: boolean } = {},
  ) {
    sql.exec(`
      CREATE TABLE IF NOT EXISTS machines (id TEXT PRIMARY KEY, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS events (thread_id TEXT NOT NULL, seq INTEGER NOT NULL, ts INTEGER NOT NULL, ev TEXT NOT NULL,
        PRIMARY KEY (thread_id, seq)) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS thread_runtimes (
        thread_id TEXT PRIMARY KEY,
        runtime_kind TEXT NOT NULL,
        machine_id TEXT,
        workspace_id TEXT,
        scope TEXT,
        epoch INTEGER NOT NULL DEFAULT 1,
        generation INTEGER NOT NULL DEFAULT 0,
        source_workspace TEXT,
        source_snapshot TEXT,
        tombstoned INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS thread_create_keys (
        scope TEXT NOT NULL,
        client_ref TEXT NOT NULL,
        request_digest TEXT NOT NULL,
        thread_id TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (scope, client_ref)
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS operation_intents (
        thread_id TEXT NOT NULL,
        op_id TEXT NOT NULL,
        request_digest TEXT NOT NULL,
        epoch INTEGER NOT NULL,
        base_generation INTEGER NOT NULL,
        source_workspace TEXT NOT NULL,
        source_snapshot TEXT NOT NULL,
        candidate_fork_id TEXT,
        status TEXT NOT NULL,
        event_seq INTEGER,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (thread_id, op_id)
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS operation_receipts (
        thread_id TEXT NOT NULL,
        op_id TEXT NOT NULL,
        request_digest TEXT NOT NULL,
        event_seq INTEGER NOT NULL,
        generation INTEGER NOT NULL,
        workspace_id TEXT NOT NULL,
        snapshot_id TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (thread_id, op_id),
        UNIQUE (thread_id, event_seq)
      ) WITHOUT ROWID;
    `);
  }

  putMachine(m: MachineInfo) {
    this.sql.run("INSERT OR REPLACE INTO machines (id, json) VALUES (?, ?)", m.id, JSON.stringify(m));
  }
  machines(): MachineInfo[] {
    return this.sql.all<{ json: string }>("SELECT json FROM machines").map((r) => JSON.parse(r.json) as MachineInfo);
  }

  putThread(t: ThreadInfo) {
    this.sql.run("INSERT OR REPLACE INTO threads (id, created_at, json) VALUES (?, ?, ?)", t.id, t.createdAt, JSON.stringify(t));
  }

  /** Reads a single thread directly from SQLite, reconciling `lastSeq` and workspace `generation`. */
  getThread(id: string): ThreadInfo | undefined {
    this.flush();
    const row = this.sql.get<{ json: string; last: number | null; gen: number | null }>(
      `SELECT json,
              (SELECT MAX(seq) FROM events WHERE thread_id = threads.id) AS last,
              (SELECT generation FROM thread_runtimes WHERE thread_id = threads.id AND runtime_kind = 'workspace') AS gen
       FROM threads WHERE id = ?`,
      id,
    );
    return row ? hydrateThread(row) : undefined;
  }

  /**
   * The event log is the source of truth for `lastSeq`: appends do not rewrite the thread row,
   * so after a restart the row can be behind the log, and reusing a seq would overwrite events.
   */
  threads(limit = 200): ThreadInfo[] {
    this.flush();
    return this.sql
      .all<{ json: string; last: number | null; gen: number | null }>(
        `SELECT json,
                (SELECT MAX(seq) FROM events WHERE thread_id = threads.id) AS last,
                (SELECT generation FROM thread_runtimes WHERE thread_id = threads.id AND runtime_kind = 'workspace') AS gen
         FROM threads ORDER BY created_at DESC LIMIT ?`,
        limit,
      )
      .map(hydrateThread);
  }

  /**
   * A thread's record and its whole log, for good. Tombstones the runtime binding and cancels
   * pending operation intents before removing events so late completions cannot recreate the
   * thread or publish against a released workspace.
   */
  deleteThread(id: string) {
    this.pendingEvents = this.pendingEvents.filter((p) => p.threadId !== id);
    const now = Date.now();
    this.sql.transaction(() => {
      const existing = this.sql.get<{ thread_id: string }>("SELECT thread_id FROM thread_runtimes WHERE thread_id = ?", id);
      if (existing) {
        this.sql.run("UPDATE thread_runtimes SET tombstoned = 1, updated_at = ? WHERE thread_id = ?", now, id);
      } else {
        this.sql.run(
          `INSERT INTO thread_runtimes
             (thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation, source_workspace, source_snapshot, tombstoned, updated_at)
           VALUES (?, 'machine', NULL, NULL, NULL, 1, 0, NULL, NULL, 1, ?)`,
          id,
          now,
        );
      }
      this.sql.run("UPDATE operation_intents SET status = 'cancelled', updated_at = ? WHERE thread_id = ? AND status = 'admitted'", now, id);
      this.sql.run("DELETE FROM events WHERE thread_id = ?", id);
      this.sql.run("DELETE FROM threads WHERE id = ?", id);
    });
  }

  /** Appends are batched into one transaction per tick: a token stream is many tiny writes. */
  appendEvent(threadId: string, e: StoredEvent) {
    this.pendingEvents.push({ threadId, e });
    if (this.o.syncAppend) return this.flush();
    if (!this.flushScheduled) {
      this.flushScheduled = true;
      queueMicrotask(() => setTimeout(() => this.flush(), 0));
    }
  }

  flush() {
    this.flushScheduled = false;
    if (!this.pendingEvents.length) return;
    const batch = this.pendingEvents.splice(0);
    this.sql.transaction(() => {
      for (const { threadId, e } of batch)
        this.sql.run("INSERT INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)", threadId, e.seq, e.ts, JSON.stringify(e.ev));
    });
  }

  /**
   * Synchronous single-allocator append: drains pending event batches first, allocates the next
   * `seq` from the event log inside one transaction, and rejects duplicate sequence inserts.
   */
  appendEventNext(threadId: string, ev: ChatEvent, ts = Date.now()): StoredEvent {
    this.flush();
    let stored!: StoredEvent;
    this.sql.transaction(() => {
      const rt = this.sql.get<{ tombstoned: number }>("SELECT tombstoned FROM thread_runtimes WHERE thread_id = ?", threadId);
      if (rt?.tombstoned) throw new WorkspaceTombstonedError(`thread ${threadId} is tombstoned`);
      const next = this.sql.get<{ next_seq: number }>("SELECT COALESCE(MAX(seq), 0) + 1 AS next_seq FROM events WHERE thread_id = ?", threadId);
      const seq = next?.next_seq ?? 1;
      this.sql.run("INSERT INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)", threadId, seq, ts, JSON.stringify(ev));
      stored = { seq, ts, ev };
    });
    return stored;
  }

  events(threadId: string, since = 0): StoredEvent[] {
    this.flush();
    return this.sql
      .all<{ seq: number; ts: number; ev: string }>("SELECT seq, ts, ev FROM events WHERE thread_id = ? AND seq > ? ORDER BY seq", threadId, since)
      .map((r) => ({ seq: r.seq, ts: r.ts, ev: JSON.parse(r.ev) as ChatEvent }));
  }

  // ---------- durable runtime bindings & holder epoch ----------

  putThreadRuntime(input: PutThreadRuntimeInput): ThreadRuntimeRecord {
    const now = input.updatedAt ?? Date.now();
    const rec: ThreadRuntimeRecord = {
      threadId: input.threadId,
      runtimeKind: input.runtimeKind,
      machineId: input.runtimeKind === "workspace" ? null : (input.machineId ?? null),
      workspaceId: input.workspaceId ?? null,
      scope: input.scope ?? null,
      epoch: input.epoch ?? 1,
      generation: input.generation ?? 0,
      sourceWorkspace: input.sourceWorkspace ?? null,
      sourceSnapshot: input.sourceSnapshot ?? null,
      tombstoned: input.tombstoned ?? false,
      updatedAt: now,
    };
    this.sql.run(
      `INSERT INTO thread_runtimes
         (thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation, source_workspace, source_snapshot, tombstoned, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(thread_id) DO UPDATE SET
         runtime_kind = excluded.runtime_kind,
         machine_id = excluded.machine_id,
         workspace_id = excluded.workspace_id,
         scope = excluded.scope,
         epoch = excluded.epoch,
         generation = excluded.generation,
         source_workspace = excluded.source_workspace,
         source_snapshot = excluded.source_snapshot,
         tombstoned = excluded.tombstoned,
         updated_at = excluded.updated_at`,
      rec.threadId,
      rec.runtimeKind,
      rec.machineId,
      rec.workspaceId,
      rec.scope,
      rec.epoch,
      rec.generation,
      rec.sourceWorkspace,
      rec.sourceSnapshot,
      rec.tombstoned ? 1 : 0,
      rec.updatedAt,
    );
    return rec;
  }

  getThreadRuntime(threadId: string): ThreadRuntimeRecord | undefined {
    const row = this.sql.get<ThreadRuntimeRow>(
      `SELECT thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation,
              source_workspace, source_snapshot, tombstoned, updated_at
       FROM thread_runtimes WHERE thread_id = ?`,
      threadId,
    );
    return row ? toThreadRuntime(row) : undefined;
  }

  /** Advances the thread's holder epoch (e.g. on handoff). Rejects tombstoned or non-increasing epochs. */
  advanceThreadEpoch(threadId: string, nextEpoch?: number): ThreadRuntimeRecord {
    const now = Date.now();
    let updated!: ThreadRuntimeRecord;
    this.sql.transaction(() => {
      const row = this.sql.get<ThreadRuntimeRow>(
        `SELECT thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation,
                source_workspace, source_snapshot, tombstoned, updated_at
         FROM thread_runtimes WHERE thread_id = ?`,
        threadId,
      );
      if (!row) throw new WorkspaceAuthorizationError(`no runtime binding for thread ${threadId}`);
      if (row.tombstoned) throw new WorkspaceTombstonedError(`thread ${threadId} is tombstoned`);
      const target = nextEpoch ?? row.epoch + 1;
      if (target <= row.epoch) throw new WorkspaceConflictError(`epoch ${target} must exceed current epoch ${row.epoch}`);
      this.sql.run("UPDATE thread_runtimes SET epoch = ?, updated_at = ? WHERE thread_id = ? AND tombstoned = 0", target, now, threadId);
      updated = toThreadRuntime({ ...row, epoch: target, updated_at: now });
    });
    return updated;
  }

  /** Permanently tombstones a thread runtime and cancels any pending operation intents. */
  tombstoneThread(threadId: string) {
    const now = Date.now();
    this.sql.transaction(() => {
      const existing = this.sql.get<{ thread_id: string }>("SELECT thread_id FROM thread_runtimes WHERE thread_id = ?", threadId);
      if (existing) {
        this.sql.run("UPDATE thread_runtimes SET tombstoned = 1, updated_at = ? WHERE thread_id = ?", now, threadId);
      } else {
        this.sql.run(
          `INSERT INTO thread_runtimes
             (thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation, source_workspace, source_snapshot, tombstoned, updated_at)
           VALUES (?, 'workspace', NULL, NULL, NULL, 1, 0, NULL, NULL, 1, ?)`,
          threadId,
          now,
        );
      }
      this.sql.run("UPDATE operation_intents SET status = 'cancelled', updated_at = ? WHERE thread_id = ? AND status = 'admitted'", now, threadId);
    });
  }

  // ---------- durable scoped create-key idempotency ----------

  getCreateKey(scope: string, clientRef: string): ThreadCreateKeyRecord | undefined {
    const row = this.sql.get<CreateKeyRow>(
      "SELECT scope, client_ref, request_digest, thread_id, created_at FROM thread_create_keys WHERE scope = ? AND client_ref = ?",
      scope,
      clientRef,
    );
    return row ? toCreateKey(row) : undefined;
  }

  /**
   * Atomically claims `(scope, clientRef)` for a new thread create request.
   * Returns `{ status: "existing", record }` on an identical digest retry and throws
   * `WorkspaceConflictError` when the same key is reused with a different request digest.
   */
  private claimCreateKeyInTx(input: ClaimCreateKeyInput): ClaimCreateKeyResult {
    const now = input.createdAt ?? Date.now();
    const existing = this.sql.get<CreateKeyRow>(
      "SELECT scope, client_ref, request_digest, thread_id, created_at FROM thread_create_keys WHERE scope = ? AND client_ref = ?",
      input.scope,
      input.clientRef,
    );
    if (existing) {
      if (existing.request_digest !== input.requestDigest) {
        throw new WorkspaceConflictError("create key reused with a different request");
      }
      return { status: "existing", record: toCreateKey(existing) };
    }
    this.sql.run(
      "INSERT INTO thread_create_keys (scope, client_ref, request_digest, thread_id, created_at) VALUES (?, ?, ?, ?, ?)",
      input.scope,
      input.clientRef,
      input.requestDigest,
      input.threadId,
      now,
    );
    return {
      status: "created",
      record: {
        scope: input.scope,
        clientRef: input.clientRef,
        requestDigest: input.requestDigest,
        threadId: input.threadId,
        createdAt: now,
      },
    };
  }

  claimCreateKey(input: ClaimCreateKeyInput): ClaimCreateKeyResult {
    let result!: ClaimCreateKeyResult;
    this.sql.transaction(() => {
      result = this.claimCreateKeyInTx(input);
    });
    return result;
  }

  /**
   * Atomically persists a new thread together with its optional durable create key and runtime
   * binding in a single SQLite transaction (no nested transactions, safe on edge Durable Objects).
   */
  createThreadRecord(input: {
    thread: ThreadInfo;
    createKey?: ClaimCreateKeyInput;
    runtime?: PutThreadRuntimeInput;
  }): { created: boolean; threadId: string } {
    let out!: { created: boolean; threadId: string };
    this.sql.transaction(() => {
      if (input.createKey) {
        const claimed = this.claimCreateKeyInTx(input.createKey);
        if (claimed.status === "existing") {
          out = { created: false, threadId: claimed.record.threadId };
          return;
        }
      }
      this.putThread(input.thread);
      if (input.runtime) this.putThreadRuntime(input.runtime);
      out = { created: true, threadId: input.thread.id };
    });
    return out;
  }

  // ---------- operation intents & durable receipts ----------

  /**
   * Admits an operation intent before work starts. Identical retries return the existing intent;
   * reusing `(threadId, opId)` with a different digest or base throws `WorkspaceConflictError`.
   */
  admitOperationIntent(input: AdmitOperationIntentInput): OperationIntentRecord {
    const now = input.createdAt ?? Date.now();
    let record!: OperationIntentRecord;
    this.sql.transaction(() => {
      const rt = this.sql.get<{ tombstoned: number }>("SELECT tombstoned FROM thread_runtimes WHERE thread_id = ?", input.threadId);
      if (rt?.tombstoned) throw new WorkspaceTombstonedError(`thread ${input.threadId} is tombstoned`);
      const existing = this.sql.get<OperationIntentRow>(
        `SELECT thread_id, op_id, request_digest, epoch, base_generation, source_workspace,
                source_snapshot, candidate_fork_id, status, event_seq, created_at, updated_at
         FROM operation_intents WHERE thread_id = ? AND op_id = ?`,
        input.threadId,
        input.opId,
      );
      if (existing) {
        const forkConflict =
          input.candidateForkId != null && existing.candidate_fork_id != null && existing.candidate_fork_id !== input.candidateForkId;
        if (
          existing.request_digest !== input.requestDigest ||
          existing.epoch !== input.epoch ||
          existing.base_generation !== input.baseGeneration ||
          existing.source_workspace !== input.sourceWorkspace ||
          existing.source_snapshot !== input.sourceSnapshot ||
          forkConflict
        ) {
          throw new WorkspaceConflictError("operation key reused with a different request");
        }
        record = toOperationIntent(existing);
        return;
      }
      this.sql.run(
        `INSERT INTO operation_intents
           (thread_id, op_id, request_digest, epoch, base_generation, source_workspace, source_snapshot, candidate_fork_id, status, event_seq, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'admitted', NULL, ?, ?)`,
        input.threadId,
        input.opId,
        input.requestDigest,
        input.epoch,
        input.baseGeneration,
        input.sourceWorkspace,
        input.sourceSnapshot,
        input.candidateForkId ?? null,
        now,
        now,
      );
      record = {
        threadId: input.threadId,
        opId: input.opId,
        requestDigest: input.requestDigest,
        epoch: input.epoch,
        baseGeneration: input.baseGeneration,
        sourceWorkspace: input.sourceWorkspace,
        sourceSnapshot: input.sourceSnapshot,
        candidateForkId: input.candidateForkId ?? null,
        status: "admitted",
        eventSeq: null,
        createdAt: now,
        updatedAt: now,
      };
    });
    return record;
  }

  /** Binds the candidate fork identifier to an admitted operation intent once created. */
  bindOperationCandidateFork(threadId: string, opId: string, candidateForkId: string): OperationIntentRecord {
    const now = Date.now();
    let record!: OperationIntentRecord;
    this.sql.transaction(() => {
      const existing = this.sql.get<OperationIntentRow>(
        `SELECT thread_id, op_id, request_digest, epoch, base_generation, source_workspace,
                source_snapshot, candidate_fork_id, status, event_seq, created_at, updated_at
         FROM operation_intents WHERE thread_id = ? AND op_id = ?`,
        threadId,
        opId,
      );
      if (!existing) throw new WorkspaceAuthorizationError(`no operation intent ${opId} for thread ${threadId}`);
      if (existing.candidate_fork_id !== null) {
        if (existing.candidate_fork_id !== candidateForkId) {
          throw new WorkspaceConflictError(`operation ${opId} is already bound to a different candidate fork`);
        }
        record = toOperationIntent(existing);
        return;
      }
      this.sql.run(
        "UPDATE operation_intents SET candidate_fork_id = ?, updated_at = ? WHERE thread_id = ? AND op_id = ?",
        candidateForkId,
        now,
        threadId,
        opId,
      );
      record = toOperationIntent({ ...existing, candidate_fork_id: candidateForkId, updated_at: now });
    });
    return record;
  }

  getOperationIntent(threadId: string, opId: string): OperationIntentRecord | undefined {
    const row = this.sql.get<OperationIntentRow>(
      `SELECT thread_id, op_id, request_digest, epoch, base_generation, source_workspace,
              source_snapshot, candidate_fork_id, status, event_seq, created_at, updated_at
       FROM operation_intents WHERE thread_id = ? AND op_id = ?`,
      threadId,
      opId,
    );
    return row ? toOperationIntent(row) : undefined;
  }

  /** Marks an in-flight operation intent as cancelled. Already-published receipts remain immutable. */
  cancelOperationIntent(threadId: string, opId: string): boolean {
    const now = Date.now();
    let cancelled = false;
    this.sql.transaction(() => {
      const row = this.sql.get<{ status: OperationIntentStatus }>(
        "SELECT status FROM operation_intents WHERE thread_id = ? AND op_id = ?",
        threadId,
        opId,
      );
      if (!row || row.status !== "admitted") return;
      this.sql.run(
        "UPDATE operation_intents SET status = 'cancelled', updated_at = ? WHERE thread_id = ? AND op_id = ? AND status = 'admitted'",
        now,
        threadId,
        opId,
      );
      cancelled = true;
    });
    return cancelled;
  }

  getOperationReceipt(threadId: string, opId: string): OperationReceipt | undefined {
    const row = this.sql.get<OperationReceiptRow>(
      `SELECT thread_id, op_id, request_digest, event_seq, generation, workspace_id, snapshot_id, created_at
       FROM operation_receipts WHERE thread_id = ? AND op_id = ?`,
      threadId,
      opId,
    );
    return row ? toOperationReceipt(row) : undefined;
  }

  /**
   * One synchronous publication transaction: drains buffered events, verifies scope, fork grant,
   * request digest, tombstone, existing receipt, cancellation, holder epoch, base generation, and
   * source workspace/snapshot atomically, then advances the logical head, increments generation,
   * allocates the next event seq from the single sequence allocator, and writes the event and
   * durable receipt in one SQLite transaction.
   */
  publishWorkspaceRevision(req: PublishWorkspaceRevisionRequest): PublishWorkspaceRevisionResult {
    if (req.seal === null) return { status: "unconfirmed" };
    const seal = req.seal;
    const now = req.ts ?? Date.now();

    // Drain any buffered events before allocating the next sequence number.
    this.flush();

    let result!: PublishWorkspaceRevisionResult;
    this.sql.transaction(() => {
      const head = this.sql.get<ThreadRuntimeRow>(
        `SELECT thread_id, runtime_kind, machine_id, workspace_id, scope, epoch, generation,
                source_workspace, source_snapshot, tombstoned, updated_at
         FROM thread_runtimes WHERE thread_id = ?`,
        req.threadId,
      );

      // Enforce owner / build-space scope before exposing any thread state.
      const sealScope = seal.scope ?? null;
      if (req.expectedScope !== undefined && req.expectedScope !== null && sealScope !== req.expectedScope) {
        throw new WorkspaceAuthorizationError("wrong owner or build space");
      }
      if (head && head.scope !== null && sealScope !== head.scope) {
        throw new WorkspaceAuthorizationError("wrong owner or build space");
      }

      if (!head || head.runtime_kind !== "workspace") {
        throw new WorkspaceAuthorizationError("no matching fork grant");
      }

      const intent = this.sql.get<OperationIntentRow>(
        `SELECT thread_id, op_id, request_digest, epoch, base_generation, source_workspace,
                source_snapshot, candidate_fork_id, status, event_seq, created_at, updated_at
         FROM operation_intents WHERE thread_id = ? AND op_id = ?`,
        req.threadId,
        req.opId,
      );

      if (
        !intent ||
        intent.candidate_fork_id === null ||
        intent.candidate_fork_id !== seal.workspace ||
        intent.source_workspace !== seal.sourceWorkspace ||
        intent.source_snapshot !== seal.sourceSnapshot
      ) {
        throw new WorkspaceAuthorizationError("no matching fork grant");
      }

      if (intent.request_digest !== req.requestDigest) {
        throw new WorkspaceConflictError("operation key reused with a different request");
      }

      if (head.tombstoned) {
        result = { status: "tombstoned" };
        return;
      }

      const previous = this.sql.get<OperationReceiptRow>(
        `SELECT thread_id, op_id, request_digest, event_seq, generation, workspace_id, snapshot_id, created_at
         FROM operation_receipts WHERE thread_id = ? AND op_id = ?`,
        req.threadId,
        req.opId,
      );
      if (previous) {
        if (previous.snapshot_id !== seal.snapshot || previous.workspace_id !== seal.workspace) {
          throw new WorkspaceConflictError("conflicting completion for the same operation");
        }
        result = {
          status: "published",
          replayed: true,
          eventSeq: previous.event_seq,
          generation: previous.generation,
          receipt: toOperationReceipt(previous),
        };
        return;
      }

      if (intent.status === "cancelled") {
        result = { status: "cancelled" };
        return;
      }

      if (
        head.epoch !== intent.epoch ||
        head.generation !== intent.base_generation ||
        head.source_workspace !== seal.sourceWorkspace ||
        head.source_snapshot !== seal.sourceSnapshot
      ) {
        if (intent.status === "admitted") {
          this.sql.run(
            "UPDATE operation_intents SET status = 'detached', updated_at = ? WHERE thread_id = ? AND op_id = ? AND status = 'admitted'",
            now,
            req.threadId,
            req.opId,
          );
        }
        result = { status: "detached" };
        return;
      }

      const nextGeneration = head.generation + 1;
      this.sql.run(
        `UPDATE thread_runtimes
         SET source_workspace = ?, source_snapshot = ?, generation = ?, updated_at = ?
         WHERE thread_id = ? AND tombstoned = 0 AND epoch = ? AND generation = ?
           AND source_workspace = ? AND source_snapshot = ?`,
        seal.workspace,
        seal.snapshot,
        nextGeneration,
        now,
        req.threadId,
        intent.epoch,
        intent.base_generation,
        seal.sourceWorkspace,
        seal.sourceSnapshot,
      );

      const verified = this.sql.get<{ generation: number; source_workspace: string | null; source_snapshot: string | null }>(
        "SELECT generation, source_workspace, source_snapshot FROM thread_runtimes WHERE thread_id = ?",
        req.threadId,
      );
      if (
        !verified ||
        verified.generation !== nextGeneration ||
        verified.source_workspace !== seal.workspace ||
        verified.source_snapshot !== seal.snapshot
      ) {
        result = { status: "detached" };
        return;
      }

      req.onBeforeEventInsert?.();

      const nextSeqRow = this.sql.get<{ next_seq: number }>(
        "SELECT COALESCE(MAX(seq), 0) + 1 AS next_seq FROM events WHERE thread_id = ?",
        req.threadId,
      );
      const seq = nextSeqRow?.next_seq ?? 1;
      const storedEvent: StoredEvent = { seq, ts: now, ev: req.event };

      // Strict INSERT: duplicate sequence numbers fail the transaction rather than overwriting.
      this.sql.run("INSERT INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)", req.threadId, seq, now, JSON.stringify(req.event));

      this.sql.run(
        `INSERT INTO operation_receipts
           (thread_id, op_id, request_digest, event_seq, generation, workspace_id, snapshot_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
        req.threadId,
        req.opId,
        req.requestDigest,
        seq,
        nextGeneration,
        seal.workspace,
        seal.snapshot,
        now,
      );

      this.sql.run(
        "UPDATE operation_intents SET status = 'published', event_seq = ?, updated_at = ? WHERE thread_id = ? AND op_id = ?",
        seq,
        now,
        req.threadId,
        req.opId,
      );

      // Keep persisted thread metadata aligned when a thread row exists.
      const threadRow = this.sql.get<{ json: string }>("SELECT json FROM threads WHERE id = ?", req.threadId);
      if (threadRow) {
        const parsed = JSON.parse(threadRow.json) as ThreadInfo;
        if (parsed.runtime?.kind === "workspace") {
          parsed.runtime = { ...parsed.runtime, generation: nextGeneration };
        }
        if (seq > parsed.lastSeq) parsed.lastSeq = seq;
        this.sql.run("UPDATE threads SET json = ? WHERE id = ?", JSON.stringify(parsed), req.threadId);
      }

      result = {
        status: "published",
        replayed: false,
        eventSeq: seq,
        generation: nextGeneration,
        event: storedEvent,
        receipt: {
          threadId: req.threadId,
          opId: req.opId,
          requestDigest: req.requestDigest,
          eventSeq: seq,
          generation: nextGeneration,
          workspaceId: seal.workspace,
          snapshotId: seal.snapshot,
          createdAt: now,
        },
      };
    });

    return result;
  }
}

/**
 * Merge runs of text/thinking deltas into one event each. A streamed answer is hundreds of
 * deltas; a chat page needs the merged text. The merged event keeps the run's last seq, so a
 * client that resumes with `since` stays exact.
 *
 * Only neighbours merge, so order and the last seq are untouched: deltas of the same message
 * (same subagent `parent`, same `messageId`, nothing in `raw`), terminal output of the same
 * tool call, and events that replace the one before them (a tool call's state, the plan, the
 * queue, the commands list, the pickers, usage).
 */
export function compact(events: StoredEvent[]): StoredEvent[] {
  const out: StoredEvent[] = [];
  for (const e of events) {
    const last = out[out.length - 1];
    const a = last?.ev;
    const b = e.ev;
    let merged: ChatEvent | null = null;
    if (!a) merged = null;
    else if ((b.t === "text" || b.t === "thinking") && a.t === b.t) {
      if (a.parent === b.parent && a.messageId === b.messageId && a.raw === undefined && b.raw === undefined) merged = { ...a, text: a.text + b.text };
    } else if (b.t === "tool" && a.t === "tool" && a.id === b.id) merged = { ...a, ...b, title: b.title || a.title };
    else if (b.t === "tool_output" && a.t === "tool_output" && a.id === b.id && a.terminalId === b.terminalId) merged = { ...a, data: a.data + b.data };
    else if (b.t === "usage" && a.t === "usage" && a.raw === undefined && b.raw === undefined) merged = { t: "usage", usage: { ...a.usage, ...b.usage } };
    else if (b.t === "plan" && a.t === "plan" && a.parent === b.parent) merged = b;
    else if ((b.t === "queue" || b.t === "commands" || b.t === "config") && a.t === b.t) merged = b;
    if (merged) out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: merged };
    else out.push(e);
  }
  return out;
}

import type { ChatEvent, MachineInfo, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { SqlDb } from "./sql.ts";

/**
 * The control plane's core tables (machines, threads, event log) on a `SqlDb`: bun:sqlite
 * locally, a Durable Object's SQLite when deployed (one object per team).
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
      CREATE TABLE IF NOT EXISTS prompt_submissions (
        thread_id TEXT NOT NULL, submission_id TEXT NOT NULL, seq INTEGER NOT NULL,
        PRIMARY KEY (thread_id, submission_id)) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS events (thread_id TEXT NOT NULL, seq INTEGER NOT NULL, ts INTEGER NOT NULL, ev TEXT NOT NULL,
        PRIMARY KEY (thread_id, seq)) WITHOUT ROWID;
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
  /**
   * The event log is the source of truth for `lastSeq`: appends do not rewrite the thread row,
   * so after a restart the row can be behind the log, and reusing a seq would overwrite events.
   */
  threads(limit = 200): ThreadInfo[] {
    this.flush();
    return this.sql
      .all<{ json: string; last: number | null }>(
        "SELECT json, (SELECT MAX(seq) FROM events WHERE thread_id = threads.id) AS last FROM threads ORDER BY created_at DESC LIMIT ?",
        limit,
      )
      .map((r) => {
        const t = JSON.parse(r.json) as ThreadInfo;
        if (r.last != null && r.last > t.lastSeq) t.lastSeq = r.last;
        return t;
      });
  }

  /** A thread's record and its whole log, for good. */
  deleteThread(id: string) {
    this.pendingEvents = this.pendingEvents.filter((p) => p.threadId !== id);
    this.sql.transaction(() => {
      this.sql.run("DELETE FROM prompt_submissions WHERE thread_id = ?", id);
      this.sql.run("DELETE FROM events WHERE thread_id = ?", id);
      this.sql.run("DELETE FROM threads WHERE id = ?", id);
    });
  }

  submission(threadId: string, submissionId: string): StoredEvent | undefined {
    const row = this.sql.get<{ seq: number; ts: number; ev: string }>(
      `SELECT e.seq, e.ts, e.ev FROM prompt_submissions p JOIN events e
       ON e.thread_id = p.thread_id AND e.seq = p.seq WHERE p.thread_id = ? AND p.submission_id = ?`,
      threadId, submissionId,
    );
    return row && { seq: row.seq, ts: row.ts, ev: JSON.parse(row.ev) as ChatEvent };
  }

  /** Appends are batched into one transaction per tick: a token stream is many tiny writes. */
  appendEvent(threadId: string, e: StoredEvent, submissionId?: string) {
    if (submissionId) {
      // Commit the receipt with its user event before notifying subscribers or dispatching.
      this.flush();
      this.sql.transaction(() => {
        this.sql.run("INSERT INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)", threadId, e.seq, e.ts, JSON.stringify(e.ev));
        this.sql.run("INSERT INTO prompt_submissions VALUES (?, ?, ?)", threadId, submissionId, e.seq);
      });
      return;
    }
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
        this.sql.run("INSERT OR REPLACE INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)", threadId, e.seq, e.ts, JSON.stringify(e.ev));
    });
  }

  events(threadId: string, since = 0): StoredEvent[] {
    this.flush();
    return this.sql
      .all<{ seq: number; ts: number; ev: string }>("SELECT seq, ts, ev FROM events WHERE thread_id = ? AND seq > ? ORDER BY seq", threadId, since)
      .map((r) => ({ seq: r.seq, ts: r.ts, ev: JSON.parse(r.ev) as ChatEvent }));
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
  // Only the final queue needs its text. Keep one ID per prompt that was in
  // the run but has since left: it may have been removed or be about to start.
  let queued: Set<string> | undefined;
  for (const [i, e] of events.entries()) {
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
    else if (b.t === "queue" && a.t === "queue") {
      queued ??= new Set();
      for (const item of a.items) queued.add(item.id);
      for (const id of a.leftIds ?? []) queued.add(id);
      merged = b;
      if (events[i + 1]?.ev.t !== "queue") {
        for (const id of b.leftIds ?? []) queued.add(id);
        for (const item of b.items) queued.delete(item.id);
        if (queued.size) merged = { ...b, leftIds: [...queued] };
        queued = undefined;
      }
    } else if ((b.t === "commands" || b.t === "config") && a.t === b.t) merged = b;
    if (merged) out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: merged };
    else out.push(e);
  }
  return out;
}

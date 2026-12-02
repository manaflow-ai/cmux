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
 */
export function compact(events: StoredEvent[]): StoredEvent[] {
  const out: StoredEvent[] = [];
  for (const e of events) {
    const last = out[out.length - 1];
    if (last && (e.ev.t === "text" || e.ev.t === "thinking") && last.ev.t === e.ev.t) {
      out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: { t: e.ev.t, text: last.ev.text + e.ev.text } };
    } else if (last && e.ev.t === "tool" && last.ev.t === "tool" && last.ev.id === e.ev.id) {
      out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: { ...last.ev, ...e.ev, title: e.ev.title || last.ev.title } };
    } else out.push(e);
  }
  return out;
}

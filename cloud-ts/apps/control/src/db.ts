import { Database } from "bun:sqlite";
import type { ChatEvent, MachineInfo, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";

/**
 * The control plane's store. bun:sqlite in WAL mode locally; the same interface is meant to
 * back onto a Durable Object's SQLite storage when deployed (one object per team), so the
 * code above it does not change.
 */
export class Store {
  readonly db: Database;
  private pendingEvents: { threadId: string; e: StoredEvent }[] = [];
  private flushScheduled = false;

  constructor(path: string) {
    this.db = new Database(path, { create: true });
    this.db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS machines (id TEXT PRIMARY KEY, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS events (thread_id TEXT NOT NULL, seq INTEGER NOT NULL, ts INTEGER NOT NULL, ev TEXT NOT NULL,
        PRIMARY KEY (thread_id, seq)) WITHOUT ROWID;
    `);
  }

  putMachine(m: MachineInfo) {
    this.db.query("INSERT OR REPLACE INTO machines (id, json) VALUES (?, ?)").run(m.id, JSON.stringify(m));
  }
  machines(): MachineInfo[] {
    return this.db
      .query<{ json: string }, []>("SELECT json FROM machines")
      .all()
      .map((r) => JSON.parse(r.json) as MachineInfo);
  }

  putThread(t: ThreadInfo) {
    this.db.query("INSERT OR REPLACE INTO threads (id, created_at, json) VALUES (?, ?, ?)").run(t.id, t.createdAt, JSON.stringify(t));
  }
  threads(limit = 200): ThreadInfo[] {
    return this.db
      .query<{ json: string }, [number]>("SELECT json FROM threads ORDER BY created_at DESC LIMIT ?")
      .all(limit)
      .map((r) => JSON.parse(r.json) as ThreadInfo);
  }

  /** Appends are batched into one transaction per tick: a token stream is many tiny writes. */
  appendEvent(threadId: string, e: StoredEvent) {
    this.pendingEvents.push({ threadId, e });
    if (!this.flushScheduled) {
      this.flushScheduled = true;
      setImmediate(() => this.flush());
    }
  }

  flush() {
    this.flushScheduled = false;
    if (!this.pendingEvents.length) return;
    const batch = this.pendingEvents.splice(0);
    const ins = this.db.query("INSERT OR REPLACE INTO events (thread_id, seq, ts, ev) VALUES (?, ?, ?, ?)");
    this.db.transaction(() => {
      for (const { threadId, e } of batch) ins.run(threadId, e.seq, e.ts, JSON.stringify(e.ev));
    })();
  }

  events(threadId: string, since = 0): StoredEvent[] {
    this.flush();
    return this.db
      .query<{ seq: number; ts: number; ev: string }, [string, number]>(
        "SELECT seq, ts, ev FROM events WHERE thread_id = ? AND seq > ? ORDER BY seq",
      )
      .all(threadId, since)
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

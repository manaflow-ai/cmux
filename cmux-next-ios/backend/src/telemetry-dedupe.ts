import { DurableObject } from "cloudflare:workers"
import type { Env } from "./env.ts"

/** How long a record id is remembered: far longer than the phone's retry backoff (5 s to 30 min). */
export const DEDUPE_RETAIN_MS = 3 * 86_400_000
/** Most ids kept per install; the oldest go first. A phone sends a few dozen records an hour. */
export const DEDUPE_MAX_IDS = 10_000

/**
 * Remembers the telemetry record ids of one install (PROTOCOL.md "Telemetry"), so a batch the phone retried
 * after a lost answer is never exported twice. One object per install id, SQLite-backed; `claim` is one
 * synchronous pass, so two concurrent retries cannot both claim the same id.
 */
export class TelemetryDedupe extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env)
    ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS seen (id TEXT PRIMARY KEY, at INTEGER NOT NULL) WITHOUT ROWID`)
    ctx.storage.sql.exec(`CREATE INDEX IF NOT EXISTS seen_at ON seen (at)`)
  }

  /** Records the ids and returns the ones not seen before, in the order given. */
  claim(ids: ReadonlyArray<string>): Array<string> {
    const sql = this.ctx.storage.sql
    const now = Date.now()
    sql.exec(`DELETE FROM seen WHERE at < ?`, now - DEDUPE_RETAIN_MS)
    const fresh: Array<string> = []
    for (const id of ids) {
      if (sql.exec(`SELECT 1 FROM seen WHERE id = ?`, id).toArray().length) continue
      sql.exec(`INSERT INTO seen (id, at) VALUES (?, ?)`, id, now)
      fresh.push(id)
    }
    const total = sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM seen`).one().n
    if (total > DEDUPE_MAX_IDS) sql.exec(`DELETE FROM seen WHERE id IN (SELECT id FROM seen ORDER BY at LIMIT ?)`, total - DEDUPE_MAX_IDS)
    return fresh
  }
}

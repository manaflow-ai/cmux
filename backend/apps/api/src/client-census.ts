import { DurableObject, waitUntil } from "cloudflare:workers"
import { envForObject } from "./build-space.ts"
import type { Env, RawEnv } from "./env.ts"
import { versionAtLeast, type GateRefusal } from "./policy-gate.ts"

/**
 * RFD 0224 Phase 6 (inventory for every surface, iOS min-version): which client versions reach cmux-api
 * and how many it refused, readable by anyone at `GET /v1/clients/census` the way the platform's
 * `/v1/cloud/census` is. Rows are (day, path, kind, version) counts: no user, team, install or IP.
 *
 * The floor: `CLIENT_MINIMUM_VERSION` (a Worker var, unset everywhere: off) refuses a client whose
 * `x-cmux-client-version` is older with `client.too_old`, on token mint and wire connect, for every team.
 * A request without the header passes (counted as version `none`): clients that never sent it are not
 * locked out by turning the floor on. A team's own `updates.minimumVersion` (policy-gate.ts) is unchanged.
 */

/** Days kept and served. */
export const CENSUS_DAYS = 14
/** Distinct rows per day; past it a new (path, kind, version) counts as version `other`. */
export const MAX_ROWS_PER_DAY = 500
/** A buffered isolate flushes at most this often, or when it holds this many distinct keys. */
const FLUSH_MS = 30_000
const FLUSH_KEYS = 64

export type CensusPath = "mint" | "connect"
export interface CensusEntry {
  readonly day: string
  readonly path: CensusPath
  readonly kind: string
  readonly version: string
  readonly seen: number
  readonly refused: number
}

const VERSION = /^\d{1,4}\.\d{1,4}(\.\d{1,6})?$/
/** A client's version: dotted, optionally a channel build (`1.0.0-nightly.1234`, scripts/ci/nightly_version.py). */
const CLIENT_VERSION = /^\d{1,4}\.\d{1,4}(\.\d{1,6})?(-[a-z]{1,16}(\.\d{1,9})?)?$/
const KIND = /^[a-z0-9][a-z0-9-]{0,31}$/

/** The census's name for a header value: a dotted or channel-build version, `none` when absent, `invalid` otherwise. */
export const censusVersion = (header: string | null | undefined): string => {
  if (header === null || header === undefined || header.trim() === "") return "none"
  const v = header.trim()
  return CLIENT_VERSION.test(v) ? v : "invalid"
}

export const censusKind = (kind: string | null | undefined): string => (kind && KIND.test(kind) ? kind : "unknown")

/** The global floor's refusal, or undefined when `CLIENT_MINIMUM_VERSION` is unset or the client meets it. */
export const floorRefusal = (env: Pick<Env, "CLIENT_MINIMUM_VERSION">, header: string | null | undefined): GateRefusal | undefined => {
  const floor = env.CLIENT_MINIMUM_VERSION?.trim()
  if (!floor || !VERSION.test(floor)) return undefined
  const v = header?.trim()
  if (!v) return undefined
  return versionAtLeast(v, floor) ? undefined : { code: "client.too_old", message: `cmux ${floor} or newer is required; update the app`, minimum_version: floor }
}

const buffer = new Map<string, { seen: number; refused: number }>()
let lastFlush = 0

/** Test hook: drop what this isolate buffered. */
export const clearCensusBuffer = () => {
  buffer.clear()
  lastFlush = 0
}

/** The UTC day of `at`, `YYYY-MM-DD`. */
export const censusDay = (at: number) => new Date(at).toISOString().slice(0, 10)

/** Pending rows, cleared. */
export const drainCensus = (): Array<CensusEntry> => {
  const out: Array<CensusEntry> = []
  for (const [key, n] of buffer) {
    const [day, path, kind, version] = key.split("\u0000") as [string, CensusPath, string, string]
    out.push({ day, path, kind, version, seen: n.seen, refused: n.refused })
  }
  buffer.clear()
  return out
}

/**
 * Counts one request. It never delays or fails the request: rows are buffered per isolate and sent
 * to the census object in the background; an unbound census (`CLIENT_CENSUS_DO`) or a failed send drops them.
 */
export const noteClient = (env: Env, path: CensusPath, kind: string | null | undefined, header: string | null | undefined, refused: boolean, now = Date.now()) => {
  const ns = env.CLIENT_CENSUS_DO
  if (!ns) return
  const key = [censusDay(now), path, censusKind(kind), censusVersion(header)].join("\u0000")
  const n = buffer.get(key) ?? { seen: 0, refused: 0 }
  n.seen += 1
  if (refused) n.refused += 1
  buffer.set(key, n)
  if (now - lastFlush < FLUSH_MS && buffer.size < FLUSH_KEYS) return
  lastFlush = now
  const rows = drainCensus()
  try {
    waitUntil(
      ns
        .get(ns.idFromName("global"))
        .record(rows)
        .catch((e: unknown) => console.error(JSON.stringify({ msg: "client census send failed", error: String(e) })))
    )
  } catch (e) {
    console.error(JSON.stringify({ msg: "client census send failed", error: String(e) }))
  }
}

/** ClientCensusDO (one instance, name "global"): the counts, CENSUS_DAYS days of them. */
export class ClientCensusDO extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, raw: RawEnv) {
    // One census for every build (ACCOUNT_WIDE_BINDINGS): nothing here is per user or per build space.
    super(ctx, envForObject(ctx, raw))
    ctx.storage.sql.exec(
      `CREATE TABLE IF NOT EXISTS counts (day TEXT NOT NULL, path TEXT NOT NULL, kind TEXT NOT NULL, version TEXT NOT NULL, seen INTEGER NOT NULL, refused INTEGER NOT NULL, PRIMARY KEY (day, path, kind, version))`
    )
  }

  record(rows: ReadonlyArray<CensusEntry>, now = Date.now()): void {
    const sql = this.ctx.storage.sql
    for (const r of rows) {
      const path: CensusPath = r.path === "mint" ? "mint" : "connect"
      const kind = censusKind(r.kind)
      let version = r.version === "none" || r.version === "invalid" || r.version === "other" ? r.version : censusVersion(r.version)
      const day = /^\d{4}-\d{2}-\d{2}$/.test(r.day) ? r.day : censusDay(now)
      const seen = Math.max(0, Math.floor(r.seen) || 0)
      const refused = Math.min(seen, Math.max(0, Math.floor(r.refused) || 0))
      if (seen === 0) continue
      const exists = sql.exec(`SELECT 1 FROM counts WHERE day = ? AND path = ? AND kind = ? AND version = ?`, day, path, kind, version).toArray().length > 0
      if (!exists && sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM counts WHERE day = ?`, day).one().n >= MAX_ROWS_PER_DAY) version = "other"
      sql.exec(
        `INSERT INTO counts (day, path, kind, version, seen, refused) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (day, path, kind, version) DO UPDATE SET seen = seen + excluded.seen, refused = refused + excluded.refused`,
        day, path, kind, version, seen, refused
      )
    }
    sql.exec(`DELETE FROM counts WHERE day < ?`, censusDay(now - CENSUS_DAYS * 86_400_000))
  }

  read(): Array<CensusEntry> {
    return this.ctx.storage.sql
      .exec<{ day: string; path: CensusPath; kind: string; version: string; seen: number; refused: number }>(`SELECT day, path, kind, version, seen, refused FROM counts ORDER BY day DESC, seen DESC`)
      .toArray()
      .map((r) => ({ day: r.day, path: r.path, kind: r.kind, version: r.version, seen: r.seen, refused: r.refused }))
  }
}

/** `GET /v1/clients/census`: public, no ids. `floor` is the global floor in force (null when off). */
export const handleClientCensus = async (env: Env, request: Request): Promise<Response> => {
  if (request.method !== "GET") return Response.json({ error: { code: "validation.invalid", message: "GET only" } }, { status: 405 })
  const floor = env.CLIENT_MINIMUM_VERSION?.trim() || null
  const ns = env.CLIENT_CENSUS_DO
  if (!ns) return Response.json({ floor, days: CENSUS_DAYS, rows: [], note: "the census is not bound in this environment" })
  const rows = await ns.get(ns.idFromName("global")).read()
  return Response.json({ floor, days: CENSUS_DAYS, rows }, { headers: { "cache-control": "public, max-age=60" } })
}

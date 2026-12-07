import type { Env } from "../env.ts"
import { connectMysql, type MysqlClient, type MysqlTarget } from "../mysql-connect.ts"
import type {
  ActorKind,
  BucketingUnit,
  CompiledSnapshot,
  FeatureFlagConfigRecord,
  FeatureFlagOverrideRecord,
  FeatureFlagRecord,
  FeatureFlagRevisionRecord,
  FeatureFlagSegmentRecord,
  FlagEnv,
  FlagKind,
  FlagPrerequisite,
  FlagRule,
  FlagSchedule,
  FlagServe,
  FlagStatus,
  JsonValue,
  SegmentDefinition,
  SubjectType
} from "./types.ts"

/**
 * PlanetScale Vitess store for cmux-next feature flags + in-isolate compiled snapshot cache.
 *
 * Reads of `/v1/flags/evaluate` serve from the in-isolate compiled snapshot for ISOLATE_TTL_MS
 * (zero PlanetScale queries on the hot path). Mutations write atomically to PlanetScale, append an
 * immutable row to `feature_flag_revisions`, and invalidate the local isolate cache immediately.
 */

const ISOLATE_TTL_MS = 30_000

export interface ActorMeta {
  readonly actor: string
  readonly actorKind: ActorKind
  readonly reason: string
}

export interface CreateFlagInput {
  readonly key: string
  readonly kind: FlagKind
  readonly description: string
  readonly owner: string
  readonly reviewBy: string
  readonly tags?: ReadonlyArray<string>
  readonly defaultValue: JsonValue
  readonly bucketingUnit?: BucketingUnit
  readonly initialEnvs?: ReadonlyArray<FlagEnv>
}

export interface UpdateFlagInput {
  readonly description?: string
  readonly owner?: string
  readonly reviewBy?: string
  readonly status?: FlagStatus
  readonly tags?: ReadonlyArray<string>
  readonly defaultValue?: JsonValue
}

export interface UpsertConfigInput {
  readonly enabled: boolean
  readonly offValue: JsonValue
  readonly bucketingUnit: BucketingUnit
  readonly salt?: string
  readonly rules: ReadonlyArray<FlagRule>
  readonly fallthrough: FlagServe
  readonly prerequisites: ReadonlyArray<FlagPrerequisite>
  readonly schedule: FlagSchedule | null
}

export interface UpsertOverrideInput {
  readonly subjectType: SubjectType
  readonly subjectId: string
  readonly value: JsonValue
  readonly variant?: string | null
  readonly payload?: JsonValue | null
  readonly reason: string
  readonly expiresAt?: string | null
}

export interface FeatureFlagsStore {
  compileSnapshot(flagEnv: FlagEnv): Promise<CompiledSnapshot>
  listFlags(filter?: { status?: FlagStatus; tag?: string; staleAsOf?: string }): Promise<Array<FeatureFlagRecord>>
  getFlag(key: string): Promise<FeatureFlagRecord | null>
  getConfig(key: string, flagEnv: FlagEnv): Promise<FeatureFlagConfigRecord | null>
  getFlagDetail(key: string): Promise<{
    flag: FeatureFlagRecord
    configs: Record<string, FeatureFlagConfigRecord>
    overrides: Array<FeatureFlagOverrideRecord>
    revisions: Array<FeatureFlagRevisionRecord>
  } | null>
  createFlag(input: CreateFlagInput, meta: ActorMeta): Promise<FeatureFlagRecord>
  updateFlag(key: string, patch: UpdateFlagInput): Promise<FeatureFlagRecord | null>
  upsertConfig(key: string, flagEnv: FlagEnv, input: UpsertConfigInput, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null>
  upsertOverride(key: string, flagEnv: FlagEnv, input: UpsertOverrideInput, actor: string): Promise<FeatureFlagOverrideRecord | null>
  deleteOverride(key: string, flagEnv: FlagEnv, subjectType: SubjectType, subjectId: string): Promise<boolean>
  listHistory(key: string, flagEnv: FlagEnv, limit?: number): Promise<Array<FeatureFlagRevisionRecord>>
  rollbackConfig(key: string, flagEnv: FlagEnv, toRevision: number, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null>
  promoteConfig(key: string, fromEnv: FlagEnv, toEnv: FlagEnv, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null>
  listSegments(): Promise<Array<FeatureFlagSegmentRecord>>
  upsertSegment(key: string, description: string, rules: SegmentDefinition, actor: string): Promise<FeatureFlagSegmentRecord>
  deleteSegment(key: string): Promise<boolean>
}

const nowMysql = (): string => new Date().toISOString().replace("T", " ").replace("Z", "")
const toIso = (v: unknown): string => {
  if (!v) return new Date(0).toISOString()
  const s = String(v)
  return s.includes("T") ? (s.endsWith("Z") ? s : `${s}Z`) : `${s.replace(" ", "T")}Z`
}
const toOptIso = (v: unknown): string | null => (v === null || v === undefined ? null : toIso(v))
const parseJson = <T>(v: unknown, fallback: T): T => {
  if (v === null || v === undefined) return fallback
  if (typeof v === "string") {
    try {
      return JSON.parse(v) as T
    } catch {
      return fallback
    }
  }
  return v as T
}
const randomHex = (bytes = 12): string => {
  const buf = new Uint8Array(bytes)
  crypto.getRandomValues(buf)
  return [...buf].map((b) => b.toString(16).padStart(2, "0")).join("")
}

const hashSnapshot = async (payload: unknown): Promise<string> => {
  const bytes = new TextEncoder().encode(JSON.stringify(payload))
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))
  const b64 = btoa(String.fromCharCode(...d)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
  return `"${b64}"`
}

const withMysql = async <T>(target: MysqlTarget, fn: (c: MysqlClient) => Promise<T>): Promise<T> => {
  const c = await connectMysql(target)
  try {
    return await fn(c)
  } finally {
    await c.end().catch(() => c.destroy())
  }
}

const withMysqlTx = async <T>(target: MysqlTarget, fn: (c: MysqlClient) => Promise<T>): Promise<T> =>
  withMysql(target, async (c) => {
    await c.query("START TRANSACTION")
    try {
      const res = await fn(c)
      await c.query("COMMIT")
      return res
    } catch (err) {
      await c.query("ROLLBACK").catch(() => undefined)
      throw err
    }
  })

const clampReason = (base: string, suffix: string): string => {
  const maxBase = Math.max(1, 512 - suffix.length)
  return `${base.slice(0, maxBase)}${suffix}`
}

const mapFlagRow = (r: Record<string, unknown>): FeatureFlagRecord => ({
  key: String(r.flag_key),
  kind: String(r.kind) as FlagKind,
  description: String(r.description),
  owner: String(r.owner),
  reviewBy: String(r.review_by),
  status: String(r.status) as FlagStatus,
  tags: parseJson<Array<string>>(r.tags, []),
  defaultValue: parseJson<JsonValue>(r.default_value, false),
  createdAt: toIso(r.created_at),
  updatedAt: toIso(r.updated_at),
  archivedAt: toOptIso(r.archived_at)
})

const mapConfigRow = (r: Record<string, unknown>): FeatureFlagConfigRecord => ({
  flagKey: String(r.flag_key),
  env: String(r.env) as FlagEnv,
  enabled: Boolean(Number(r.enabled)),
  offValue: parseJson<JsonValue>(r.off_value, false),
  bucketingUnit: String(r.bucketing_unit) as BucketingUnit,
  salt: String(r.salt),
  rules: parseJson<Array<FlagRule>>(r.rules, []),
  fallthrough: parseJson<FlagServe>(r.fallthrough, { value: false }),
  prerequisites: parseJson<Array<FlagPrerequisite>>(r.prerequisites, []),
  schedule: parseJson<FlagSchedule | null>(r.schedule, null),
  revision: Number(r.revision),
  updatedBy: String(r.updated_by),
  updatedAt: toIso(r.updated_at)
})

const mapOverrideRow = (r: Record<string, unknown>): FeatureFlagOverrideRecord => ({
  flagKey: String(r.flag_key),
  env: String(r.env) as FlagEnv,
  subjectType: String(r.subject_type) as SubjectType,
  subjectId: String(r.subject_id),
  value: parseJson<JsonValue>(r.value, false),
  variant: r.variant ? String(r.variant) : null,
  payload: r.payload === null || r.payload === undefined ? null : parseJson<JsonValue>(r.payload, null),
  reason: String(r.reason),
  expiresAt: toOptIso(r.expires_at),
  updatedBy: String(r.updated_by),
  updatedAt: toIso(r.updated_at)
})

const mapSegmentRow = (r: Record<string, unknown>): FeatureFlagSegmentRecord => ({
  key: String(r.segment_key),
  description: String(r.description),
  rules: parseJson<SegmentDefinition>(r.rules, {}),
  updatedBy: String(r.updated_by),
  updatedAt: toIso(r.updated_at)
})

const mapRevisionRow = (r: Record<string, unknown>): FeatureFlagRevisionRecord => ({
  id: String(r.id),
  flagKey: String(r.flag_key),
  env: String(r.env) as FlagEnv,
  revision: Number(r.revision),
  snapshot: parseJson<FeatureFlagConfigRecord>(r.snapshot, {} as FeatureFlagConfigRecord),
  actor: String(r.actor),
  actorKind: String(r.actor_kind) as ActorKind,
  reason: String(r.reason),
  createdAt: toIso(r.created_at)
})

export class MysqlFeatureFlagsStore implements FeatureFlagsStore {
  private readonly rw: MysqlTarget
  private readonly ro: MysqlTarget

  constructor(rw: MysqlTarget, ro?: MysqlTarget) {
    this.rw = rw
    this.ro = ro ?? rw
  }

  async compileSnapshot(flagEnv: FlagEnv): Promise<CompiledSnapshot> {
    return withMysql(this.ro, async (c) => {
      const [flagRows] = (await c.query("SELECT * FROM feature_flags ORDER BY flag_key")) as [Array<Record<string, unknown>>]
      const [cfgRows] = (await c.query("SELECT * FROM feature_flag_configs WHERE env = ? ORDER BY flag_key", [flagEnv])) as [Array<Record<string, unknown>>]
      const [ovRows] = (await c.query("SELECT * FROM feature_flag_overrides WHERE env = ? ORDER BY flag_key, subject_type, subject_id", [flagEnv])) as [Array<Record<string, unknown>>]
      const [segRows] = (await c.query("SELECT * FROM feature_flag_segments ORDER BY segment_key")) as [Array<Record<string, unknown>>]
      const flags: Record<string, FeatureFlagRecord> = {}
      for (const r of flagRows) { const f = mapFlagRow(r); flags[f.key] = f }
      const configs: Record<string, FeatureFlagConfigRecord> = {}
      for (const r of cfgRows) { const cfg = mapConfigRow(r); configs[cfg.flagKey] = cfg }
      const overrides: Record<string, Array<FeatureFlagOverrideRecord>> = {}
      for (const r of ovRows) {
        const ov = mapOverrideRow(r)
        ;(overrides[ov.flagKey] ??= []).push(ov)
      }
      const segments: Record<string, FeatureFlagSegmentRecord> = {}
      for (const r of segRows) { const seg = mapSegmentRow(r); segments[seg.key] = seg }
      const etag = await hashSnapshot({ env: flagEnv, flags, configs, overrides, segments })
      return { env: flagEnv, etag, compiledAt: new Date().toISOString(), flags, configs, overrides, segments }
    })
  }

  async listFlags(filter: { status?: FlagStatus; tag?: string; staleAsOf?: string } = {}): Promise<Array<FeatureFlagRecord>> {
    return withMysql(this.ro, async (c) => {
      const [rows] = (await c.query("SELECT * FROM feature_flags ORDER BY flag_key")) as [Array<Record<string, unknown>>]
      let out = rows.map(mapFlagRow)
      if (filter.status) out = out.filter((f) => f.status === filter.status)
      if (filter.tag) out = out.filter((f) => f.tags.includes(filter.tag!))
      if (filter.staleAsOf) out = out.filter((f) => f.status === "active" && f.reviewBy < filter.staleAsOf!)
      return out
    })
  }

  async getFlag(key: string): Promise<FeatureFlagRecord | null> {
    return withMysql(this.ro, async (c) => {
      const [rows] = (await c.query("SELECT * FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      return rows[0] ? mapFlagRow(rows[0]) : null
    })
  }

  async getConfig(key: string, flagEnv: FlagEnv): Promise<FeatureFlagConfigRecord | null> {
    return withMysql(this.rw, async (c) => {
      const [rows] = (await c.query("SELECT * FROM feature_flag_configs WHERE flag_key = ? AND env = ?", [key, flagEnv])) as [Array<Record<string, unknown>>]
      return rows[0] ? mapConfigRow(rows[0]) : null
    })
  }

  async getFlagDetail(key: string) {
    return withMysql(this.ro, async (c) => {
      const [flagRows] = (await c.query("SELECT * FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      if (!flagRows[0]) return null
      const [cfgRows] = (await c.query("SELECT * FROM feature_flag_configs WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      const [ovRows] = (await c.query("SELECT * FROM feature_flag_overrides WHERE flag_key = ? ORDER BY env, subject_type, subject_id", [key])) as [Array<Record<string, unknown>>]
      const [revRows] = (await c.query("SELECT * FROM feature_flag_revisions WHERE flag_key = ? ORDER BY created_at DESC, revision DESC LIMIT 30", [key])) as [Array<Record<string, unknown>>]
      const configs: Record<string, FeatureFlagConfigRecord> = {}
      for (const r of cfgRows) { const cfg = mapConfigRow(r); configs[cfg.env] = cfg }
      return {
        flag: mapFlagRow(flagRows[0]),
        configs,
        overrides: ovRows.map(mapOverrideRow),
        revisions: revRows.map(mapRevisionRow)
      }
    })
  }

  async createFlag(input: CreateFlagInput, meta: ActorMeta): Promise<FeatureFlagRecord> {
    const now = nowMysql()
    const envs: ReadonlyArray<FlagEnv> = input.initialEnvs?.length ? input.initialEnvs : ["development", "staging", "production"]
    return withMysqlTx(this.rw, async (c) => {
      await c.query(
        "INSERT INTO feature_flags (flag_key, kind, description, owner, review_by, status, tags, default_value, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 'active', ?, ?, ?, ?)",
        [input.key, input.kind, input.description, input.owner, input.reviewBy, JSON.stringify(input.tags ?? []), JSON.stringify(input.defaultValue), now, now]
      )
      for (const e of envs) {
        const salt = randomHex(12)
        const fallthrough: FlagServe = input.kind === "boolean"
          ? { rollout: { percentage: 0, onValue: true, offValue: false } }
          : { value: input.defaultValue }
        const cfg: FeatureFlagConfigRecord = {
          flagKey: input.key,
          env: e,
          enabled: true,
          offValue: input.defaultValue,
          bucketingUnit: input.bucketingUnit ?? "install_id",
          salt,
          rules: [],
          fallthrough,
          prerequisites: [],
          schedule: null,
          revision: 1,
          updatedBy: meta.actor,
          updatedAt: toIso(now)
        }
        await c.query(
          "INSERT INTO feature_flag_configs (flag_key, env, enabled, off_value, bucketing_unit, salt, rules, fallthrough, prerequisites, schedule, revision, updated_by, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 1, ?, ?)",
          [cfg.flagKey, cfg.env, 1, JSON.stringify(cfg.offValue), cfg.bucketingUnit, cfg.salt, "[]", JSON.stringify(cfg.fallthrough), "[]", meta.actor, now]
        )
        await c.query(
          "INSERT INTO feature_flag_revisions (id, flag_key, env, revision, snapshot, actor, actor_kind, reason, created_at) VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?)",
          [`rev_${randomHex(12)}`, cfg.flagKey, cfg.env, JSON.stringify(cfg), meta.actor, meta.actorKind, meta.reason.slice(0, 512), now]
        )
      }
      const [rows] = (await c.query("SELECT * FROM feature_flags WHERE flag_key = ?", [input.key])) as [Array<Record<string, unknown>>]
      return mapFlagRow(rows[0]!)
    })
  }

  async updateFlag(key: string, patch: UpdateFlagInput): Promise<FeatureFlagRecord | null> {
    return withMysql(this.rw, async (c) => {
      const [existingRows] = (await c.query("SELECT * FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      if (!existingRows[0]) return null
      const cur = mapFlagRow(existingRows[0])
      const now = nowMysql()
      const status = patch.status ?? cur.status
      const archivedAt = status === "active" ? null : cur.archivedAt ? cur.archivedAt.replace("T", " ").replace("Z", "") : now
      await c.query(
        "UPDATE feature_flags SET description = ?, owner = ?, review_by = ?, status = ?, tags = ?, default_value = ?, updated_at = ?, archived_at = ? WHERE flag_key = ?",
        [
          patch.description ?? cur.description,
          patch.owner ?? cur.owner,
          patch.reviewBy ?? cur.reviewBy,
          status,
          JSON.stringify(patch.tags ?? cur.tags),
          JSON.stringify(patch.defaultValue !== undefined ? patch.defaultValue : cur.defaultValue),
          now,
          archivedAt,
          key
        ]
      )
      const [rows] = (await c.query("SELECT * FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      return mapFlagRow(rows[0]!)
    })
  }

  async upsertConfig(key: string, flagEnv: FlagEnv, input: UpsertConfigInput, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null> {
    return withMysqlTx(this.rw, async (c) => {
      const [flagRows] = (await c.query("SELECT flag_key FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      if (!flagRows[0]) return null
      const [curRows] = (await c.query("SELECT revision, salt FROM feature_flag_configs WHERE flag_key = ? AND env = ? FOR UPDATE", [key, flagEnv])) as [Array<Record<string, unknown>>]
      const nextRev = curRows[0] ? Number(curRows[0].revision) + 1 : 1
      const salt = input.salt?.trim() || (curRows[0] ? String(curRows[0].salt) : randomHex(12))
      const now = nowMysql()
      const nextCfg: FeatureFlagConfigRecord = {
        flagKey: key,
        env: flagEnv,
        enabled: input.enabled,
        offValue: input.offValue,
        bucketingUnit: input.bucketingUnit,
        salt,
        rules: input.rules,
        fallthrough: input.fallthrough,
        prerequisites: input.prerequisites,
        schedule: input.schedule,
        revision: nextRev,
        updatedBy: meta.actor,
        updatedAt: toIso(now)
      }
      await c.query(
        `INSERT INTO feature_flag_configs (flag_key, env, enabled, off_value, bucketing_unit, salt, rules, fallthrough, prerequisites, schedule, revision, updated_by, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE enabled=VALUES(enabled), off_value=VALUES(off_value), bucketing_unit=VALUES(bucketing_unit), salt=VALUES(salt), rules=VALUES(rules), fallthrough=VALUES(fallthrough), prerequisites=VALUES(prerequisites), schedule=VALUES(schedule), revision=VALUES(revision), updated_by=VALUES(updated_by), updated_at=VALUES(updated_at)`,
        [
          key, flagEnv, input.enabled ? 1 : 0, JSON.stringify(input.offValue), input.bucketingUnit, salt,
          JSON.stringify(input.rules), JSON.stringify(input.fallthrough), JSON.stringify(input.prerequisites),
          input.schedule ? JSON.stringify(input.schedule) : null, nextRev, meta.actor, now
        ]
      )
      await c.query(
        "INSERT INTO feature_flag_revisions (id, flag_key, env, revision, snapshot, actor, actor_kind, reason, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [`rev_${randomHex(12)}`, key, flagEnv, nextRev, JSON.stringify(nextCfg), meta.actor, meta.actorKind, meta.reason.slice(0, 512), now]
      )
      return nextCfg
    })
  }

  async upsertOverride(key: string, flagEnv: FlagEnv, input: UpsertOverrideInput, actor: string): Promise<FeatureFlagOverrideRecord | null> {
    return withMysql(this.rw, async (c) => {
      const [flagRows] = (await c.query("SELECT flag_key FROM feature_flags WHERE flag_key = ?", [key])) as [Array<Record<string, unknown>>]
      if (!flagRows[0]) return null
      const now = nowMysql()
      const exp = input.expiresAt ? new Date(input.expiresAt).toISOString().replace("T", " ").replace("Z", "") : null
      await c.query(
        `INSERT INTO feature_flag_overrides (flag_key, env, subject_type, subject_id, value, variant, payload, reason, expires_at, updated_by, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE value=VALUES(value), variant=VALUES(variant), payload=VALUES(payload), reason=VALUES(reason), expires_at=VALUES(expires_at), updated_by=VALUES(updated_by), updated_at=VALUES(updated_at)`,
        [
          key, flagEnv, input.subjectType, input.subjectId, JSON.stringify(input.value),
          input.variant ?? null, input.payload !== undefined && input.payload !== null ? JSON.stringify(input.payload) : null,
          input.reason, exp, actor, now
        ]
      )
      return {
        flagKey: key, env: flagEnv, subjectType: input.subjectType, subjectId: input.subjectId,
        value: input.value, variant: input.variant ?? null, payload: input.payload ?? null,
        reason: input.reason, expiresAt: exp ? toIso(exp) : null, updatedBy: actor, updatedAt: toIso(now)
      }
    })
  }

  async deleteOverride(key: string, flagEnv: FlagEnv, subjectType: SubjectType, subjectId: string): Promise<boolean> {
    return withMysql(this.rw, async (c) => {
      const [res] = (await c.query(
        "DELETE FROM feature_flag_overrides WHERE flag_key = ? AND env = ? AND subject_type = ? AND subject_id = ?",
        [key, flagEnv, subjectType, subjectId]
      )) as [{ affectedRows?: number }]
      return Number(res.affectedRows ?? 0) > 0
    })
  }

  async listHistory(key: string, flagEnv: FlagEnv, limit = 50): Promise<Array<FeatureFlagRevisionRecord>> {
    return withMysql(this.ro, async (c) => {
      const bounded = Math.max(1, Math.min(200, Math.floor(limit)))
      const [rows] = (await c.query(
        `SELECT * FROM feature_flag_revisions WHERE flag_key = ? AND env = ? ORDER BY revision DESC LIMIT ${bounded}`,
        [key, flagEnv]
      )) as [Array<Record<string, unknown>>]
      return rows.map(mapRevisionRow)
    })
  }

  async rollbackConfig(key: string, flagEnv: FlagEnv, toRevision: number, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null> {
    const target = await withMysql(this.rw, async (c) => {
      const [rows] = (await c.query(
        "SELECT * FROM feature_flag_revisions WHERE flag_key = ? AND env = ? AND revision = ? LIMIT 1",
        [key, flagEnv, toRevision]
      )) as [Array<Record<string, unknown>>]
      return rows[0] ? mapRevisionRow(rows[0]) : null
    })
    if (!target) return null
    const snap = target.snapshot
    return this.upsertConfig(key, flagEnv, {
      enabled: snap.enabled,
      offValue: snap.offValue,
      bucketingUnit: snap.bucketingUnit,
      salt: snap.salt,
      rules: snap.rules,
      fallthrough: snap.fallthrough,
      prerequisites: snap.prerequisites,
      schedule: snap.schedule
    }, { ...meta, reason: clampReason(meta.reason, ` (rollback to rev ${toRevision})`) })
  }

  async promoteConfig(key: string, fromEnv: FlagEnv, toEnv: FlagEnv, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null> {
    const src = await this.getConfig(key, fromEnv)
    if (!src) return null
    return this.upsertConfig(key, toEnv, {
      enabled: src.enabled,
      offValue: src.offValue,
      bucketingUnit: src.bucketingUnit,
      salt: src.salt,
      rules: src.rules,
      fallthrough: src.fallthrough,
      prerequisites: src.prerequisites,
      schedule: src.schedule
    }, { ...meta, reason: clampReason(meta.reason, ` (promoted from ${fromEnv} rev ${src.revision})`) })
  }

  async listSegments(): Promise<Array<FeatureFlagSegmentRecord>> {
    return withMysql(this.ro, async (c) => {
      const [rows] = (await c.query("SELECT * FROM feature_flag_segments ORDER BY segment_key")) as [Array<Record<string, unknown>>]
      return rows.map(mapSegmentRow)
    })
  }

  async upsertSegment(key: string, description: string, rules: SegmentDefinition, actor: string): Promise<FeatureFlagSegmentRecord> {
    return withMysql(this.rw, async (c) => {
      const now = nowMysql()
      await c.query(
        `INSERT INTO feature_flag_segments (segment_key, description, rules, updated_by, updated_at)
         VALUES (?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE description=VALUES(description), rules=VALUES(rules), updated_by=VALUES(updated_by), updated_at=VALUES(updated_at)`,
        [key, description, JSON.stringify(rules), actor, now]
      )
      return { key, description, rules, updatedBy: actor, updatedAt: toIso(now) }
    })
  }

  async deleteSegment(key: string): Promise<boolean> {
    return withMysql(this.rw, async (c) => {
      const [res] = (await c.query("DELETE FROM feature_flag_segments WHERE segment_key = ?", [key])) as [{ affectedRows?: number }]
      return Number(res.affectedRows ?? 0) > 0
    })
  }
}

/** In-memory store for deterministic unit/workerd tests. */
export class MemoryFeatureFlagsStore implements FeatureFlagsStore {
  private readonly flags = new Map<string, FeatureFlagRecord>()
  private readonly configs = new Map<string, FeatureFlagConfigRecord>()
  private readonly overrides = new Map<string, FeatureFlagOverrideRecord>()
  private readonly segments = new Map<string, FeatureFlagSegmentRecord>()
  private readonly revisions: Array<FeatureFlagRevisionRecord> = []

  private cfgKey = (key: string, env: FlagEnv) => `${key}\0${env}`
  private ovKey = (key: string, env: FlagEnv, st: SubjectType, id: string) => `${key}\0${env}\0${st}\0${id}`

  async compileSnapshot(flagEnv: FlagEnv): Promise<CompiledSnapshot> {
    const flags = Object.fromEntries([...this.flags.entries()].sort(([a], [b]) => a.localeCompare(b)))
    const configs: Record<string, FeatureFlagConfigRecord> = {}
    for (const cfg of this.configs.values()) if (cfg.env === flagEnv) configs[cfg.flagKey] = cfg
    const overrides: Record<string, Array<FeatureFlagOverrideRecord>> = {}
    for (const ov of this.overrides.values()) if (ov.env === flagEnv) (overrides[ov.flagKey] ??= []).push(ov)
    const segments = Object.fromEntries([...this.segments.entries()].sort(([a], [b]) => a.localeCompare(b)))
    const etag = await hashSnapshot({ env: flagEnv, flags, configs, overrides, segments })
    return { env: flagEnv, etag, compiledAt: new Date().toISOString(), flags, configs, overrides, segments }
  }

  async listFlags(filter: { status?: FlagStatus; tag?: string; staleAsOf?: string } = {}): Promise<Array<FeatureFlagRecord>> {
    let out = [...this.flags.values()].sort((a, b) => a.key.localeCompare(b.key))
    if (filter.status) out = out.filter((f) => f.status === filter.status)
    if (filter.tag) out = out.filter((f) => f.tags.includes(filter.tag!))
    if (filter.staleAsOf) out = out.filter((f) => f.status === "active" && f.reviewBy < filter.staleAsOf!)
    return out
  }

  async getFlag(key: string) { return this.flags.get(key) ?? null }
  async getConfig(key: string, flagEnv: FlagEnv) { return this.configs.get(this.cfgKey(key, flagEnv)) ?? null }

  async getFlagDetail(key: string) {
    const flag = this.flags.get(key)
    if (!flag) return null
    const configs: Record<string, FeatureFlagConfigRecord> = {}
    for (const cfg of this.configs.values()) if (cfg.flagKey === key) configs[cfg.env] = cfg
    const overrides = [...this.overrides.values()].filter((o) => o.flagKey === key)
    const revisions = this.revisions.filter((r) => r.flagKey === key).sort((a, b) => b.revision - a.revision).slice(0, 30)
    return { flag, configs, overrides, revisions }
  }

  async createFlag(input: CreateFlagInput, meta: ActorMeta): Promise<FeatureFlagRecord> {
    if (this.flags.has(input.key)) throw Object.assign(new Error("duplicate flag"), { code: "ER_DUP_ENTRY" })
    const now = new Date().toISOString()
    const rec: FeatureFlagRecord = {
      key: input.key, kind: input.kind, description: input.description, owner: input.owner,
      reviewBy: input.reviewBy, status: "active", tags: [...(input.tags ?? [])],
      defaultValue: input.defaultValue, createdAt: now, updatedAt: now, archivedAt: null
    }
    this.flags.set(input.key, rec)
    const envs: ReadonlyArray<FlagEnv> = input.initialEnvs?.length ? input.initialEnvs : ["development", "staging", "production"]
    for (const e of envs) {
      const fallthrough: FlagServe = input.kind === "boolean"
        ? { rollout: { percentage: 0, onValue: true, offValue: false } }
        : { value: input.defaultValue }
      const cfg: FeatureFlagConfigRecord = {
        flagKey: input.key, env: e, enabled: true, offValue: input.defaultValue,
        bucketingUnit: input.bucketingUnit ?? "install_id", salt: randomHex(12),
        rules: [], fallthrough, prerequisites: [], schedule: null, revision: 1, updatedBy: meta.actor, updatedAt: now
      }
      this.configs.set(this.cfgKey(input.key, e), cfg)
      this.revisions.push({ id: `rev_${randomHex(12)}`, flagKey: input.key, env: e, revision: 1, snapshot: cfg, actor: meta.actor, actorKind: meta.actorKind, reason: meta.reason, createdAt: now })
    }
    return rec
  }

  async updateFlag(key: string, patch: UpdateFlagInput): Promise<FeatureFlagRecord | null> {
    const cur = this.flags.get(key)
    if (!cur) return null
    const now = new Date().toISOString()
    const status = patch.status ?? cur.status
    const next: FeatureFlagRecord = {
      ...cur,
      description: patch.description ?? cur.description,
      owner: patch.owner ?? cur.owner,
      reviewBy: patch.reviewBy ?? cur.reviewBy,
      status,
      tags: patch.tags ? [...patch.tags] : cur.tags,
      defaultValue: patch.defaultValue !== undefined ? patch.defaultValue : cur.defaultValue,
      updatedAt: now,
      archivedAt: status === "active" ? null : cur.archivedAt ?? now
    }
    this.flags.set(key, next)
    return next
  }

  async upsertConfig(key: string, flagEnv: FlagEnv, input: UpsertConfigInput, meta: ActorMeta): Promise<FeatureFlagConfigRecord | null> {
    if (!this.flags.has(key)) return null
    const cur = this.configs.get(this.cfgKey(key, flagEnv))
    const nextRev = cur ? cur.revision + 1 : 1
    const now = new Date().toISOString()
    const next: FeatureFlagConfigRecord = {
      flagKey: key, env: flagEnv, enabled: input.enabled, offValue: input.offValue,
      bucketingUnit: input.bucketingUnit, salt: input.salt?.trim() || cur?.salt || randomHex(12),
      rules: input.rules, fallthrough: input.fallthrough, prerequisites: input.prerequisites,
      schedule: input.schedule, revision: nextRev, updatedBy: meta.actor, updatedAt: now
    }
    this.configs.set(this.cfgKey(key, flagEnv), next)
    this.revisions.push({ id: `rev_${randomHex(12)}`, flagKey: key, env: flagEnv, revision: nextRev, snapshot: next, actor: meta.actor, actorKind: meta.actorKind, reason: meta.reason, createdAt: now })
    return next
  }

  async upsertOverride(key: string, flagEnv: FlagEnv, input: UpsertOverrideInput, actor: string): Promise<FeatureFlagOverrideRecord | null> {
    if (!this.flags.has(key)) return null
    const now = new Date().toISOString()
    const rec: FeatureFlagOverrideRecord = {
      flagKey: key, env: flagEnv, subjectType: input.subjectType, subjectId: input.subjectId,
      value: input.value, variant: input.variant ?? null, payload: input.payload ?? null,
      reason: input.reason, expiresAt: input.expiresAt ?? null, updatedBy: actor, updatedAt: now
    }
    this.overrides.set(this.ovKey(key, flagEnv, input.subjectType, input.subjectId), rec)
    return rec
  }

  async deleteOverride(key: string, flagEnv: FlagEnv, subjectType: SubjectType, subjectId: string) {
    return this.overrides.delete(this.ovKey(key, flagEnv, subjectType, subjectId))
  }

  async listHistory(key: string, flagEnv: FlagEnv, limit = 50) {
    return this.revisions.filter((r) => r.flagKey === key && r.env === flagEnv).sort((a, b) => b.revision - a.revision).slice(0, limit)
  }

  async rollbackConfig(key: string, flagEnv: FlagEnv, toRevision: number, meta: ActorMeta) {
    const target = this.revisions.find((r) => r.flagKey === key && r.env === flagEnv && r.revision === toRevision)
    if (!target) return null
    const s = target.snapshot
    return this.upsertConfig(key, flagEnv, {
      enabled: s.enabled, offValue: s.offValue, bucketingUnit: s.bucketingUnit, salt: s.salt,
      rules: s.rules, fallthrough: s.fallthrough, prerequisites: s.prerequisites, schedule: s.schedule
    }, { ...meta, reason: `${meta.reason} (rollback to rev ${toRevision})` })
  }

  async promoteConfig(key: string, fromEnv: FlagEnv, toEnv: FlagEnv, meta: ActorMeta) {
    const src = this.configs.get(this.cfgKey(key, fromEnv))
    if (!src) return null
    return this.upsertConfig(key, toEnv, {
      enabled: src.enabled, offValue: src.offValue, bucketingUnit: src.bucketingUnit, salt: src.salt,
      rules: src.rules, fallthrough: src.fallthrough, prerequisites: src.prerequisites, schedule: src.schedule
    }, { ...meta, reason: `${meta.reason} (promoted from ${fromEnv} rev ${src.revision})` })
  }

  async listSegments() { return [...this.segments.values()].sort((a, b) => a.key.localeCompare(b.key)) }

  async upsertSegment(key: string, description: string, rules: SegmentDefinition, actor: string): Promise<FeatureFlagSegmentRecord> {
    const rec: FeatureFlagSegmentRecord = { key, description, rules, updatedBy: actor, updatedAt: new Date().toISOString() }
    this.segments.set(key, rec)
    return rec
  }

  async deleteSegment(key: string) { return this.segments.delete(key) }
}

const snapshotCache = new Map<FlagEnv, { at: number; snapshot: CompiledSnapshot }>()
const pendingSnapshots = new Map<FlagEnv, Promise<CompiledSnapshot | null>>()
const cacheGen = new Map<FlagEnv, number>()
let testStoreOverride: FeatureFlagsStore | null = null

const bumpGen = (flagEnv?: FlagEnv) => {
  if (flagEnv) {
    cacheGen.set(flagEnv, (cacheGen.get(flagEnv) ?? 0) + 1)
  } else {
    for (const env of ["development", "staging", "production"] as const) {
      cacheGen.set(env, (cacheGen.get(env) ?? 0) + 1)
    }
  }
}

/** Test hook: inject a MemoryFeatureFlagsStore and clear isolate cache. */
export const setFeatureFlagsStoreForTest = (store: FeatureFlagsStore | null) => {
  testStoreOverride = store
  snapshotCache.clear()
  pendingSnapshots.clear()
  bumpGen()
}

export const invalidateFlagSnapshotCache = (flagEnv?: FlagEnv) => {
  bumpGen(flagEnv)
  if (flagEnv) {
    snapshotCache.delete(flagEnv)
    pendingSnapshots.delete(flagEnv)
  } else {
    snapshotCache.clear()
    pendingSnapshots.clear()
  }
}

export const storeFromEnv = (env: Env): FeatureFlagsStore | null => {
  if (testStoreOverride) return testStoreOverride
  if (!env.PS_MYSQL) return null
  return new MysqlFeatureFlagsStore(env.PS_MYSQL, env.PS_MYSQL_RO ?? env.PS_MYSQL)
}

export const readCompiledSnapshot = async (
  env: Env,
  flagEnv: FlagEnv,
  fresh = false
): Promise<CompiledSnapshot | null> => {
  const existing = snapshotCache.get(flagEnv)
  if (!fresh && existing && Date.now() - existing.at < ISOLATE_TTL_MS) return existing.snapshot
  if (!fresh) {
    const inFlight = pendingSnapshots.get(flagEnv)
    if (inFlight) return inFlight
  }
  const store = storeFromEnv(env)
  if (!store) return null
  const startGen = cacheGen.get(flagEnv) ?? 0
  let work!: Promise<CompiledSnapshot | null>
  work = (async () => {
    try {
      const snapshot = await store.compileSnapshot(flagEnv)
      if (!fresh && (cacheGen.get(flagEnv) ?? 0) === startGen) {
        snapshotCache.set(flagEnv, { at: Date.now(), snapshot })
      }
      return snapshot
    } catch (err) {
      // Serve stale cached snapshot on transient DB outage when non-fresh.
      if (!fresh && existing) return existing.snapshot
      throw err
    } finally {
      if (!fresh && pendingSnapshots.get(flagEnv) === work) {
        pendingSnapshots.delete(flagEnv)
      }
    }
  })()
  if (!fresh) pendingSnapshots.set(flagEnv, work)
  return work
}

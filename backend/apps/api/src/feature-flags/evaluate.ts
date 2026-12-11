import type {
  BucketingUnit,
  CompiledSnapshot,
  EvaluationContext,
  FeatureFlagConfigRecord,
  FeatureFlagOverrideRecord,
  FeatureFlagSegmentRecord,
  FlagEvaluation,
  FlagPredicate,
  FlagServe,
  JsonValue,
  SubjectType
} from "./types.ts"

/**
 * Pure, deterministic feature-flag evaluation engine.
 *
 * Runs with zero I/O inside Cloudflare Worker isolates (and in CLI/MCP `simulate` and tests).
 * Bucketing uses WebCrypto SHA-256 mod 10,000 (0.01% precision), sticky per (flagKey, salt, unitId).
 */

const BUCKET_MODULO = 10_000
const OVERRIDE_PRECEDENCE: ReadonlyArray<SubjectType> = ["user", "email", "install", "team", "cohort"]
const UNSAFE_KEYS = new Set(["__proto__", "constructor", "prototype"])

const ownGet = <T>(record: Readonly<Record<string, T>>, key: string): T | undefined =>
  !UNSAFE_KEYS.has(key) && Object.hasOwn(record, key) ? record[key] : undefined

/** Deterministic integer in [0, 9999] from SHA-256(key:salt:subject). */
export const computeBucket = async (flagKey: string, salt: string, subject: string): Promise<number> => {
  const bytes = new TextEncoder().encode(`${flagKey}:${salt}:${subject}`)
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))
  const num = (((digest[0]! << 24) | (digest[1]! << 16) | (digest[2]! << 8) | digest[3]!) >>> 0)
  return num % BUCKET_MODULO
}

/** Parse a semver-like string (`v1.2.3-nightly.4` -> `{ major, minor, patch, pre }`), null if invalid. */
export const parseSemver = (raw: unknown): { major: number; minor: number; patch: number; pre: string } | null => {
  if (typeof raw !== "string") return null
  const m = /^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(raw.trim())
  if (!m) return null
  return { major: Number(m[1]), minor: Number(m[2] ?? 0), patch: Number(m[3] ?? 0), pre: m[4] ?? "" }
}

/** Standard SemVer 2.0 ordering (numeric prerelease identifiers compare numerically). */
export const compareSemver = (a: unknown, b: unknown): number | null => {
  const pa = parseSemver(a)
  const pb = parseSemver(b)
  if (!pa || !pb) return null
  for (const [x, y] of [[pa.major, pb.major], [pa.minor, pb.minor], [pa.patch, pb.patch]] as const) {
    if (x !== y) return x < y ? -1 : 1
  }
  if (pa.pre === pb.pre) return 0
  if (!pa.pre) return 1
  if (!pb.pre) return -1
  const aParts = pa.pre.split(".")
  const bParts = pb.pre.split(".")
  const len = Math.max(aParts.length, bParts.length)
  for (let i = 0; i < len; i++) {
    const ai = aParts[i]
    const bi = bParts[i]
    if (ai === undefined) return -1
    if (bi === undefined) return 1
    if (ai === bi) continue
    const aNum = /^\d+$/.test(ai)
    const bNum = /^\d+$/.test(bi)
    if (aNum && bNum) return Number(ai) < Number(bi) ? -1 : 1
    if (aNum !== bNum) return aNum ? -1 : 1
    return ai < bi ? -1 : 1
  }
  return 0
}

/** Key-order-independent deep equality for JSON values (safe across MySQL JSON column rewrites). */
export const jsonEqual = (a: unknown, b: unknown): boolean => {
  if (a === b) return true
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false
  if (Array.isArray(a) || Array.isArray(b)) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false
    for (let i = 0; i < a.length; i++) if (!jsonEqual(a[i], b[i])) return false
    return true
  }
  const ak = Object.keys(a as Record<string, unknown>)
  const bk = Object.keys(b as Record<string, unknown>)
  if (ak.length !== bk.length) return false
  for (const k of ak) {
    if (!Object.hasOwn(b, k)) return false
    if (!jsonEqual((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k])) return false
  }
  return true
}

const resolveAttr = (ctx: EvaluationContext, attr: string): JsonValue | undefined => {
  switch (attr) {
    case "distinct_id": return ctx.distinctId
    case "install_id": return ctx.installId
    case "device_id": return ctx.deviceId
    case "user_id": return ctx.userId
    case "team_id": return ctx.teamId
    case "email": return ctx.email
    case "email_domain": return ctx.emailDomain ?? (ctx.email?.includes("@") ? ctx.email.split("@")[1]?.toLowerCase() : undefined)
    case "plan_id": return ctx.planId
    case "channel": return ctx.channel
    case "platform": return ctx.platform
    case "app_version": return ctx.appVersion
    case "os_version": return ctx.osVersion
    case "country": return ctx.country
    case "cohort": return ctx.cohort
    default: {
      if (!ctx.traits) return undefined
      const key = attr.startsWith("traits.") ? attr.slice(7) : attr
      return ownGet(ctx.traits, key)
    }
  }
}

const subjectValue = (ctx: EvaluationContext, type: SubjectType): string | undefined => {
  switch (type) {
    case "user": return ctx.userId
    case "team": return ctx.teamId
    case "install": return ctx.installId ?? ctx.distinctId
    case "email": return ctx.email?.toLowerCase()
    case "cohort": return ctx.cohort
  }
}

const bucketingSubject = (ctx: EvaluationContext, unit: BucketingUnit): string | undefined => {
  switch (unit) {
    case "install_id": return ctx.installId ?? ctx.distinctId ?? ctx.deviceId
    case "user_id": return ctx.userId
    case "team_id": return ctx.teamId
    case "device_id": return ctx.deviceId ?? ctx.installId
  }
}

const matchSegment = (
  segment: FeatureFlagSegmentRecord | undefined,
  ctx: EvaluationContext,
  segments: Readonly<Record<string, FeatureFlagSegmentRecord>>,
  seen: Set<string>
): boolean => {
  if (!segment || seen.has(segment.key)) return false
  seen.add(segment.key)
  const def = segment.rules
  for (const ex of def.excluded ?? []) {
    const val = subjectValue(ctx, ex.subjectType)
    if (val !== undefined && val === (ex.subjectType === "email" ? ex.subjectId.toLowerCase() : ex.subjectId)) return false
  }
  for (const inc of def.included ?? []) {
    const val = subjectValue(ctx, inc.subjectType)
    if (val !== undefined && val === (inc.subjectType === "email" ? inc.subjectId.toLowerCase() : inc.subjectId)) return true
  }
  for (const group of def.groups ?? []) {
    if (group.every((p) => matchPredicate(p, ctx, segments, seen))) return true
  }
  return false
}

const matchPredicate = (
  pred: FlagPredicate,
  ctx: EvaluationContext,
  segments: Readonly<Record<string, FeatureFlagSegmentRecord>>,
  seenSegments: Set<string>
): boolean => {
  if (pred.op === "in_segment") {
    const segKey = typeof pred.value === "string" ? pred.value : ""
    return matchSegment(ownGet(segments, segKey), ctx, segments, new Set(seenSegments))
  }
  const actual = resolveAttr(ctx, pred.attr)
  if (pred.op === "exists") return Boolean(pred.value) ? actual !== undefined && actual !== null : actual === undefined || actual === null
  if (actual === undefined || actual === null) return pred.op === "neq" || pred.op === "not_in"
  switch (pred.op) {
    case "eq": return jsonEqual(actual, pred.value)
    case "neq": return !jsonEqual(actual, pred.value)
    case "in": return Array.isArray(pred.value) && pred.value.some((v) => jsonEqual(actual, v))
    case "not_in": return !Array.isArray(pred.value) || !pred.value.some((v) => jsonEqual(actual, v))
    case "contains": return typeof actual === "string" && typeof pred.value === "string" && actual.includes(pred.value)
    case "starts_with": return typeof actual === "string" && typeof pred.value === "string" && actual.startsWith(pred.value)
    case "ends_with": return typeof actual === "string" && typeof pred.value === "string" && actual.endsWith(pred.value)
    case "regex": {
      if (typeof actual !== "string" || typeof pred.value !== "string" || pred.value.length > 128) return false
      try {
        return new RegExp(pred.value).test(actual)
      } catch {
        return false
      }
    }
    case "semver_gte": { const c = compareSemver(actual, pred.value); return c !== null && c >= 0 }
    case "semver_gt": { const c = compareSemver(actual, pred.value); return c !== null && c > 0 }
    case "semver_lte": { const c = compareSemver(actual, pred.value); return c !== null && c <= 0 }
    case "semver_lt": { const c = compareSemver(actual, pred.value); return c !== null && c < 0 }
    case "gt": return typeof actual === "number" && typeof pred.value === "number" && actual > pred.value
    case "gte": return typeof actual === "number" && typeof pred.value === "number" && actual >= pred.value
    case "lt": return typeof actual === "number" && typeof pred.value === "number" && actual < pred.value
    case "lte": return typeof actual === "number" && typeof pred.value === "number" && actual <= pred.value
  }
}

const findOverride = (
  overrides: ReadonlyArray<FeatureFlagOverrideRecord> | undefined,
  ctx: EvaluationContext,
  nowMs: number
): FeatureFlagOverrideRecord | undefined => {
  if (!overrides?.length) return undefined
  for (const type of OVERRIDE_PRECEDENCE) {
    const val = subjectValue(ctx, type)
    if (!val) continue
    const hit = overrides.find((o) => {
      if (o.subjectType !== type) return false
      if (o.expiresAt && Date.parse(o.expiresAt) <= nowMs) return false
      const target = type === "email" ? o.subjectId.toLowerCase() : o.subjectId
      return target === val
    })
    if (hit) return hit
  }
  return undefined
}

const activeRampPercentage = (cfg: FeatureFlagConfigRecord, nowMs: number): number | undefined => {
  const ramp = cfg.schedule?.ramp
  if (!ramp?.length) return undefined
  let active: { at: number; pct: number } | undefined
  for (const step of ramp) {
    const t = Date.parse(step.at)
    if (!Number.isNaN(t) && t <= nowMs && (!active || t >= active.at)) active = { at: t, pct: step.percentage }
  }
  return active?.pct
}

const resolveServe = async (
  flagKey: string,
  cfg: FeatureFlagConfigRecord,
  serve: FlagServe,
  ctx: EvaluationContext,
  overridePct?: number
): Promise<{ value: JsonValue; variant?: string; payload?: JsonValue; bucket?: number }> => {
  if (serve.value !== undefined) {
    return {
      value: serve.value,
      ...(serve.variant !== undefined ? { variant: serve.variant } : {}),
      ...(serve.payload !== undefined ? { payload: serve.payload } : {})
    }
  }
  if (serve.rollout) {
    const pct = overridePct ?? serve.rollout.percentage
    const offVal = serve.rollout.offValue ?? cfg.offValue
    if (pct <= 0) {
      return { value: offVal, ...(serve.rollout.offVariant ? { variant: serve.rollout.offVariant } : {}) }
    }
    if (pct >= 100) {
      return {
        value: serve.rollout.onValue,
        ...(serve.rollout.onVariant ? { variant: serve.rollout.onVariant } : {}),
        ...(serve.rollout.payload !== undefined ? { payload: serve.rollout.payload } : {})
      }
    }
    const unitId = bucketingSubject(ctx, cfg.bucketingUnit)
    if (!unitId) return { value: offVal, ...(serve.rollout.offVariant ? { variant: serve.rollout.offVariant } : {}) }
    const bucket = await computeBucket(flagKey, serve.rollout.salt ?? serve.salt ?? cfg.salt, unitId)
    const threshold = Math.round(pct * 100)
    if (bucket < threshold) {
      return {
        value: serve.rollout.onValue,
        ...(serve.rollout.onVariant ? { variant: serve.rollout.onVariant } : {}),
        ...(serve.rollout.payload !== undefined ? { payload: serve.rollout.payload } : {}),
        bucket
      }
    }
    return { value: offVal, ...(serve.rollout.offVariant ? { variant: serve.rollout.offVariant } : {}), bucket }
  }
  if (serve.weights?.length) {
    const unitId = bucketingSubject(ctx, cfg.bucketingUnit)
    if (!unitId) return { value: cfg.offValue }
    const bucket = await computeBucket(flagKey, serve.salt ?? cfg.salt, unitId)
    let cursor = 0
    for (const w of serve.weights) {
      cursor += Math.round(w.weight * 100)
      if (bucket < cursor) {
        return {
          value: w.value,
          variant: w.variant,
          ...(w.payload !== undefined ? { payload: w.payload } : {}),
          bucket
        }
      }
    }
    return { value: cfg.offValue, bucket }
  }
  return { value: cfg.offValue }
}

interface InternalEval {
  readonly result: FlagEvaluation
  readonly cyclic?: boolean
}

const evaluateOne = async (
  snapshot: CompiledSnapshot,
  flagKey: string,
  ctx: EvaluationContext,
  nowMs: number,
  stack: Set<string>,
  memo: Map<string, FlagEvaluation>
): Promise<InternalEval> => {
  const cached = memo.get(flagKey)
  if (cached) return { result: cached }
  const flag = ownGet(snapshot.flags, flagKey)
  if (!flag) return { result: { key: flagKey, value: false, reason: "not_found", revision: 0 } }
  const cfg = ownGet(snapshot.configs, flagKey)
  const rev = cfg?.revision ?? 0
  if (flag.status !== "active") {
    const res: FlagEvaluation = { key: flagKey, value: flag.defaultValue, reason: "archived", revision: rev }
    memo.set(flagKey, res)
    return { result: res }
  }
  if (!cfg || !cfg.enabled) {
    const res: FlagEvaluation = { key: flagKey, value: cfg ? cfg.offValue : flag.defaultValue, reason: "disabled", revision: rev }
    memo.set(flagKey, res)
    return { result: res }
  }
  if (cfg.schedule?.startsAt && Date.parse(cfg.schedule.startsAt) > nowMs) {
    const res: FlagEvaluation = { key: flagKey, value: cfg.offValue, reason: "schedule_inactive", revision: rev }
    memo.set(flagKey, res)
    return { result: res }
  }
  if (cfg.schedule?.endsAt && Date.parse(cfg.schedule.endsAt) <= nowMs) {
    const res: FlagEvaluation = { key: flagKey, value: cfg.offValue, reason: "schedule_inactive", revision: rev }
    memo.set(flagKey, res)
    return { result: res }
  }
  if (stack.has(flagKey)) {
    return { result: { key: flagKey, value: cfg.offValue, reason: "prerequisite_failed", revision: rev }, cyclic: true }
  }
  stack.add(flagKey)
  for (const prereq of cfg.prerequisites) {
    const dep = await evaluateOne(snapshot, prereq.flagKey, ctx, nowMs, stack, memo)
    if (dep.cyclic || !jsonEqual(dep.result.value, prereq.equals)) {
      stack.delete(flagKey)
      const res: FlagEvaluation = { key: flagKey, value: cfg.offValue, reason: "prerequisite_failed", revision: rev }
      if (!dep.cyclic) memo.set(flagKey, res)
      return { result: res, cyclic: dep.cyclic }
    }
  }
  stack.delete(flagKey)
  const hit = findOverride(ownGet(snapshot.overrides, flagKey), ctx, nowMs)
  if (hit) {
    const res: FlagEvaluation = {
      key: flagKey,
      value: hit.value,
      ...(hit.variant ? { variant: hit.variant } : {}),
      ...(hit.payload !== null ? { payload: hit.payload } : {}),
      reason: "override",
      revision: rev
    }
    memo.set(flagKey, res)
    return { result: res }
  }
  for (const rule of cfg.rules) {
    if (rule.clauses.every((p) => matchPredicate(p, ctx, snapshot.segments, new Set()))) {
      const served = await resolveServe(flagKey, cfg, rule.serve, ctx)
      const res: FlagEvaluation = { key: flagKey, ...served, reason: "rule_match", ruleId: rule.id, revision: rev }
      memo.set(flagKey, res)
      return { result: res }
    }
  }
  const rampPct = activeRampPercentage(cfg, nowMs)
  const served = await resolveServe(flagKey, cfg, cfg.fallthrough, ctx, rampPct)
  const res: FlagEvaluation = { key: flagKey, ...served, reason: "fallthrough", revision: rev }
  memo.set(flagKey, res)
  return { result: res }
}

export const evaluateFlag = async (
  snapshot: CompiledSnapshot,
  flagKey: string,
  ctx: EvaluationContext,
  nowMs = Date.now()
): Promise<FlagEvaluation> => (await evaluateOne(snapshot, flagKey, ctx, nowMs, new Set(), new Map())).result

export interface BatchEvaluationResult {
  readonly env: string
  readonly etag: string
  readonly evaluatedAt: string
  readonly ttlSeconds: number
  readonly flags: Record<string, FlagEvaluation>
  /** PostHog-compatible map for drop-in clients (`boolean | string`). */
  readonly featureFlags: Record<string, boolean | string>
  /** PostHog-compatible payloads map. */
  readonly featureFlagPayloads: Record<string, JsonValue>
}

export const computeResultEtag = async (env: string, flags: Record<string, FlagEvaluation>): Promise<string> => {
  const bytes = new TextEncoder().encode(JSON.stringify({ env, flags }))
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))
  const b64 = btoa(String.fromCharCode(...digest)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
  return `"${b64}"`
}

export const evaluateAll = async (
  snapshot: CompiledSnapshot,
  ctx: EvaluationContext,
  opts: { readonly keys?: ReadonlyArray<string>; readonly nowMs?: number; readonly ttlSeconds?: number } = {}
): Promise<BatchEvaluationResult> => {
  const nowMs = opts.nowMs ?? Date.now()
  const memo = new Map<string, FlagEvaluation>()
  const targetKeys = opts.keys?.length
    ? opts.keys.filter((k) => !UNSAFE_KEYS.has(k))
    : Object.keys(snapshot.flags).filter((k) => ownGet(snapshot.flags, k)?.status === "active").sort()
  const flags: Record<string, FlagEvaluation> = Object.create(null)
  const featureFlags: Record<string, boolean | string> = Object.create(null)
  const featureFlagPayloads: Record<string, JsonValue> = Object.create(null)
  for (const key of targetKeys) {
    const { result: res } = await evaluateOne(snapshot, key, ctx, nowMs, new Set(), memo)
    flags[key] = res
    if (typeof res.value === "boolean" || typeof res.value === "string") {
      featureFlags[key] = res.value
    } else if (res.variant) {
      featureFlags[key] = res.variant
    } else {
      featureFlags[key] = Boolean(res.value)
    }
    if (res.payload !== undefined) {
      featureFlagPayloads[key] = res.payload
    } else if (typeof res.value === "object" && res.value !== null) {
      featureFlagPayloads[key] = res.value
    }
  }
  const etag = await computeResultEtag(snapshot.env, flags)
  return {
    env: snapshot.env,
    etag,
    evaluatedAt: new Date(nowMs).toISOString(),
    ttlSeconds: opts.ttlSeconds ?? 300,
    flags,
    featureFlags,
    featureFlagPayloads
  }
}

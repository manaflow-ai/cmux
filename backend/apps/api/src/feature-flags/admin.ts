import type { Env } from "../env.ts"
import { readRawBody } from "../ingress/verify.ts"
import { evaluateAll } from "./evaluate.ts"
import { invalidateFlagSnapshotCache, readCompiledSnapshot, type ActorMeta, type FeatureFlagsStore } from "./store.ts"
import { logAdminMutation } from "./telemetry.ts"
import {
  envFromWorker,
  isAsciiString,
  isValidActorKind,
  isValidBucketingUnit,
  isValidEnv,
  isValidFlagKey,
  isValidKind,
  isValidOwner,
  isValidReviewDate,
  isValidSegmentKey,
  isValidStatus,
  isValidSubjectType,
  validatePredicate,
  validateSchedule,
  validateServe,
  type EvaluationContext,
  type FlagEnv,
  type FlagPrerequisite,
  type FlagRule,
  type FlagSchedule,
  type FlagServe,
  type JsonValue,
  type SegmentDefinition,
  type SubjectType
} from "./types.ts"

/**
 * Operator / CLI / MCP admin endpoints for cmux-next feature flags (`/internal/v1/flags/*`).
 * Protected by constant-time Bearer compare against `FEATURE_FLAGS_ADMIN_TOKEN`.
 */

const MAX_ADMIN_BODY_BYTES = 256 * 1024

const json = (status: number, body: unknown) =>
  Response.json(body, { status, headers: { "cache-control": "no-store" } })

const fail = (status: number, code: string, message: string) =>
  json(status, { error: { code, message } })

type JsonReadResult =
  | { readonly ok: true; readonly body: Record<string, unknown> }
  | { readonly ok: false; readonly response: Response }

const readJson = async (request: Request): Promise<JsonReadResult> => {
  const raw = await readRawBody(request, MAX_ADMIN_BODY_BYTES)
  if (!raw.ok) return { ok: false, response: fail(raw.status, "validation.too_large", raw.message) }
  try {
    const parsed = JSON.parse(raw.text) as unknown
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return { ok: false, response: fail(400, "validation.invalid", "JSON object body required") }
    }
    return { ok: true, body: parsed as Record<string, unknown> }
  } catch {
    return { ok: false, response: fail(400, "validation.invalid", "invalid JSON body") }
  }
}

const safeDecode = (s: string): string | null => {
  try {
    return decodeURIComponent(s)
  } catch {
    return null
  }
}

const headerActor = (request: Request, body?: Record<string, unknown>): string => {
  const raw = typeof body?.actor === "string" && body.actor.trim()
    ? body.actor.trim()
    : (request.headers.get("x-cmux-actor") ?? "admin").trim()
  return raw.slice(0, 128) || "admin"
}

const actorFrom = (request: Request, body: Record<string, unknown>): ActorMeta | string => {
  const reason = typeof body.reason === "string" ? body.reason.trim() : ""
  if (reason.length < 3 || reason.length > 512) return "reason (3 to 512 characters) is required"
  const rawKind = typeof body.actorKind === "string" ? body.actorKind.trim() : (request.headers.get("x-cmux-actor-kind") ?? "api").trim()
  const actorKind = isValidActorKind(rawKind) ? rawKind : "api"
  return { actor: headerActor(request, body), actorKind, reason }
}

const validateRules = (raw: unknown): string | null => {
  if (!Array.isArray(raw)) return "rules must be an array"
  if (raw.length > 64) return "at most 64 targeting rules per flag"
  for (const r of raw) {
    if (!r || typeof r !== "object" || Array.isArray(r)) return "each rule must be an object"
    const rec = r as Record<string, unknown>
    if (typeof rec.id !== "string" || !rec.id.trim() || rec.id.length > 64) return "each rule needs a non-empty id (<= 64 chars)"
    if (!Array.isArray(rec.clauses) || rec.clauses.length > 32) return "rule.clauses must be an array (<= 32)"
    for (const c of rec.clauses) {
      const err = validatePredicate(c)
      if (err) return `rule ${rec.id}: ${err}`
    }
    const serveErr = validateServe(rec.serve)
    if (serveErr) return `rule ${rec.id}: ${serveErr}`
  }
  return null
}

const validatePrerequisites = (raw: unknown, selfKey: string): string | null => {
  if (!Array.isArray(raw)) return "prerequisites must be an array"
  if (raw.length > 16) return "at most 16 prerequisites"
  for (const p of raw) {
    if (!p || typeof p !== "object" || Array.isArray(p)) return "each prerequisite must be an object"
    const rec = p as Record<string, unknown>
    if (!isValidFlagKey(rec.flagKey)) return `invalid prerequisite flagKey: ${String(rec.flagKey)}`
    if (rec.flagKey === selfKey) return "a flag cannot depend on itself as a prerequisite"
    if (rec.equals === undefined) return "prerequisite.equals is required"
  }
  return null
}

const validateSegmentRules = (raw: unknown): string | null => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "rules must be an object"
  const def = raw as Record<string, unknown>
  for (const listName of ["included", "excluded"] as const) {
    if (def[listName] !== undefined) {
      if (!Array.isArray(def[listName])) return `rules.${listName} must be an array`
      for (const item of def[listName] as Array<Record<string, unknown>>) {
        if (!item || !isValidSubjectType(item.subjectType) || !isAsciiString(item.subjectId, 191)) {
          return `invalid entry in rules.${listName}`
        }
      }
    }
  }
  if (def.groups !== undefined) {
    if (!Array.isArray(def.groups)) return "rules.groups must be an array"
    for (const g of def.groups) {
      if (!Array.isArray(g)) return "each group in rules.groups must be an array of predicates"
      for (const p of g) {
        const err = validatePredicate(p)
        if (err) return err
      }
    }
  }
  return null
}

export const handleAdminFlags = async (
  env: Env,
  store: FeatureFlagsStore,
  request: Request,
  path: string
): Promise<Response> => {
  const url = new URL(request.url)
  const method = request.method
  const defaultEnv = envFromWorker(env.ENVIRONMENT)

  // GET /internal/v1/flags
  if (path === "/internal/v1/flags" && method === "GET") {
    const statusParam = url.searchParams.get("status")
    if (statusParam && !isValidStatus(statusParam)) return fail(400, "validation.invalid", "invalid status")
    const envParam = url.searchParams.get("env")
    if (envParam && !isValidEnv(envParam)) return fail(400, "validation.invalid", "invalid env")
    const targetEnv: FlagEnv = (envParam as FlagEnv | null) ?? defaultEnv
    const stale = url.searchParams.get("stale") === "1" || url.searchParams.get("stale") === "true"
    const tag = url.searchParams.get("tag") ?? undefined
    const [flags, snap] = await Promise.all([
      store.listFlags({ status: statusParam ? (statusParam as any) : undefined, tag, staleAsOf: stale ? new Date().toISOString().slice(0, 10) : undefined }),
      readCompiledSnapshot(env, targetEnv, true)
    ])
    return json(200, {
      env: targetEnv,
      flags: flags.map((f) => ({ ...f, config: snap?.configs[f.key] ?? null, overrideCount: snap?.overrides[f.key]?.length ?? 0 }))
    })
  }

  // POST /internal/v1/flags
  if (path === "/internal/v1/flags" && method === "POST") {
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    if (!isValidFlagKey(body.key)) return fail(400, "validation.invalid", "key must be positive kebab-case ending in -release, -experiment, or -permission")
    if (!isValidKind(body.kind)) return fail(400, "validation.invalid", "kind must be boolean, multivariate, or json")
    if (typeof body.description !== "string" || !body.description.trim() || body.description.length > 512) return fail(400, "validation.invalid", "description (1..512 chars) required")
    if (!isValidOwner(body.owner)) return fail(400, "validation.invalid", "valid owner handle required")
    if (!isValidReviewDate(body.reviewBy)) return fail(400, "validation.invalid", "reviewBy must be YYYY-MM-DD")
    if (body.defaultValue === undefined) return fail(400, "validation.invalid", "defaultValue is required")
    if (body.bucketingUnit !== undefined && !isValidBucketingUnit(body.bucketingUnit)) return fail(400, "validation.invalid", "invalid bucketingUnit")
    const tags = Array.isArray(body.tags) ? body.tags.filter((t): t is string => typeof t === "string" && t.trim().length > 0 && t.length <= 64).slice(0, 20) : []
    const meta = actorFrom(request, body)
    if (typeof meta === "string") return fail(400, "validation.invalid", meta)
    try {
      const flag = await store.createFlag({
        key: body.key,
        kind: body.kind,
        description: body.description.trim(),
        owner: body.owner,
        reviewBy: body.reviewBy,
        tags,
        defaultValue: body.defaultValue as JsonValue,
        bucketingUnit: body.bucketingUnit
      }, meta)
      invalidateFlagSnapshotCache()
      logAdminMutation({ op: "create", env: "all", flagKey: flag.key, actor: meta.actor, actorKind: meta.actorKind, reason: meta.reason })
      return json(201, { flag })
    } catch (e) {
      if ((e as { code?: string })?.code === "ER_DUP_ENTRY") return fail(409, "flag.exists", `flag '${body.key}' already exists`)
      throw e
    }
  }

  // Segments: GET / PUT / DELETE /internal/v1/flags/segments[/:key]
  if (path === "/internal/v1/flags/segments" && method === "GET") {
    return json(200, { segments: await store.listSegments() })
  }
  const segMatch = path.match(/^\/internal\/v1\/flags\/segments\/([^/]+)$/)
  if (segMatch) {
    const segKey = safeDecode(segMatch[1]!)
    if (!segKey || !isValidSegmentKey(segKey)) return fail(400, "validation.invalid", "segment key must be lowercase kebab-case")
    if (method === "PUT") {
      const parsed = await readJson(request)
      if (!parsed.ok) return parsed.response
      const body = parsed.body
      if (typeof body.description !== "string" || !body.description.trim() || body.description.length > 512) return fail(400, "validation.invalid", "description (1..512 chars) required")
      const err = validateSegmentRules(body.rules)
      if (err) return fail(400, "validation.invalid", err)
      const actor = headerActor(request, body)
      const segment = await store.upsertSegment(segKey, body.description.trim(), body.rules as SegmentDefinition, actor)
      invalidateFlagSnapshotCache()
      logAdminMutation({ op: "segment_upsert", env: "all", segmentKey: segKey, actor })
      return json(200, { segment })
    }
    if (method === "DELETE") {
      const deleted = await store.deleteSegment(segKey)
      invalidateFlagSnapshotCache()
      if (deleted) logAdminMutation({ op: "segment_delete", env: "all", segmentKey: segKey, actor: headerActor(request) })
      return deleted ? json(200, { deleted: true }) : fail(404, "segment.not_found", "segment not found")
    }
    return fail(405, "method.not_allowed", "PUT or DELETE only")
  }

  // POST /internal/v1/flags/simulate
  if (path === "/internal/v1/flags/simulate" && method === "POST") {
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    const targetEnv: FlagEnv = body.env === undefined ? defaultEnv : isValidEnv(body.env) ? body.env : ("" as FlagEnv)
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const snap = await readCompiledSnapshot(env, targetEnv, true)
    if (!snap) return fail(503, "flags.unavailable", "feature flags store unavailable")
    const ctx = (body.context && typeof body.context === "object" ? body.context : {}) as EvaluationContext
    const keys = Array.isArray(body.keys) ? body.keys.filter((k): k is string => typeof k === "string") : undefined
    const nowMs = typeof body.now === "string" && !Number.isNaN(Date.parse(body.now)) ? Date.parse(body.now) : Date.now()
    const evaluated = await evaluateAll(snap, ctx, { keys, nowMs })
    return json(200, { ...evaluated, simulated: true })
  }

  // POST /internal/v1/flags/promote
  if (path === "/internal/v1/flags/promote" && method === "POST") {
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    if (!isValidFlagKey(body.key)) return fail(400, "validation.invalid", "invalid flag key")
    if (!isValidEnv(body.fromEnv) || !isValidEnv(body.toEnv) || body.fromEnv === body.toEnv) return fail(400, "validation.invalid", "valid distinct fromEnv and toEnv required")
    const meta = actorFrom(request, body)
    if (typeof meta === "string") return fail(400, "validation.invalid", meta)
    const config = await store.promoteConfig(body.key, body.fromEnv, body.toEnv, meta)
    if (!config) return fail(404, "flag.not_found", "source flag config not found")
    invalidateFlagSnapshotCache(body.toEnv)
    logAdminMutation({
      op: "promote",
      env: body.toEnv,
      fromEnv: body.fromEnv,
      flagKey: body.key,
      revision: config.revision,
      enabled: config.enabled,
      rolloutPct: config.fallthrough.rollout?.percentage,
      actor: meta.actor,
      actorKind: meta.actorKind,
      reason: meta.reason
    })
    return json(200, { config })
  }

  // GET /internal/v1/flags/snapshot/:env
  const snapMatch = path.match(/^\/internal\/v1\/flags\/snapshot\/([^/]+)$/)
  if (snapMatch && method === "GET") {
    const targetEnv = snapMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const snap = await readCompiledSnapshot(env, targetEnv, true)
    if (!snap) return fail(503, "flags.unavailable", "store unavailable")
    return json(200, snap)
  }

  // Per-flag routes: /internal/v1/flags/:key[/...]
  const keyMatch = path.match(/^\/internal\/v1\/flags\/([^/]+)(?:\/(.*))?$/)
  if (!keyMatch) return fail(404, "not_found", "not found")
  const flagKey = safeDecode(keyMatch[1]!)
  if (!flagKey) return fail(400, "validation.invalid", "malformed flag key encoding")
  const rest = keyMatch[2] ?? ""

  if (!rest) {
    if (method === "GET") {
      const detail = await store.getFlagDetail(flagKey)
      return detail ? json(200, detail) : fail(404, "flag.not_found", "flag not found")
    }
    if (method === "PATCH") {
      const parsed = await readJson(request)
      if (!parsed.ok) return parsed.response
      const body = parsed.body
      if (body.description !== undefined && (typeof body.description !== "string" || !body.description.trim() || body.description.length > 512)) {
        return fail(400, "validation.invalid", "description must be 1..512 chars")
      }
      if (body.owner !== undefined && !isValidOwner(body.owner)) return fail(400, "validation.invalid", "invalid owner")
      if (body.reviewBy !== undefined && !isValidReviewDate(body.reviewBy)) return fail(400, "validation.invalid", "reviewBy must be YYYY-MM-DD")
      if (body.status !== undefined && !isValidStatus(body.status)) return fail(400, "validation.invalid", "invalid status")
      const tags = body.tags !== undefined
        ? (Array.isArray(body.tags) ? body.tags.filter((t): t is string => typeof t === "string" && t.trim().length > 0 && t.length <= 64).slice(0, 20) : null)
        : undefined
      if (tags === null) return fail(400, "validation.invalid", "tags must be an array of strings")
      const updated = await store.updateFlag(flagKey, {
        description: typeof body.description === "string" ? body.description.trim() : undefined,
        owner: body.owner,
        reviewBy: body.reviewBy,
        status: body.status,
        tags,
        defaultValue: body.defaultValue !== undefined ? (body.defaultValue as JsonValue) : undefined
      })
      invalidateFlagSnapshotCache()
      if (updated) logAdminMutation({ op: "patch", env: "all", flagKey, actor: headerActor(request, body) })
      return updated ? json(200, { flag: updated }) : fail(404, "flag.not_found", "flag not found")
    }
    return fail(405, "method.not_allowed", "GET or PATCH only")
  }

  // PUT /internal/v1/flags/:key/config/:env
  const cfgMatch = rest.match(/^config\/([^/]+)$/)
  if (cfgMatch && method === "PUT") {
    const targetEnv = cfgMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    if (typeof body.enabled !== "boolean") return fail(400, "validation.invalid", "enabled (boolean) required")
    if (body.offValue === undefined) return fail(400, "validation.invalid", "offValue required")
    const bucketingUnit = body.bucketingUnit ?? "install_id"
    if (!isValidBucketingUnit(bucketingUnit)) return fail(400, "validation.invalid", "invalid bucketingUnit")
    if (body.salt !== undefined && !isAsciiString(body.salt, 64)) return fail(400, "validation.invalid", "salt must be ASCII (1..64 chars)")
    const rulesErr = validateRules(body.rules ?? [])
    if (rulesErr) return fail(400, "validation.invalid", rulesErr)
    const fallErr = validateServe(body.fallthrough)
    if (fallErr) return fail(400, "validation.invalid", `fallthrough: ${fallErr}`)
    const prereqErr = validatePrerequisites(body.prerequisites ?? [], flagKey)
    if (prereqErr) return fail(400, "validation.invalid", prereqErr)
    const schedErr = validateSchedule(body.schedule ?? null)
    if (schedErr) return fail(400, "validation.invalid", schedErr)
    const meta = actorFrom(request, body)
    if (typeof meta === "string") return fail(400, "validation.invalid", meta)
    const config = await store.upsertConfig(flagKey, targetEnv, {
      enabled: body.enabled,
      offValue: body.offValue as JsonValue,
      bucketingUnit,
      salt: typeof body.salt === "string" ? body.salt : undefined,
      rules: (body.rules ?? []) as Array<FlagRule>,
      fallthrough: body.fallthrough as FlagServe,
      prerequisites: (body.prerequisites ?? []) as Array<FlagPrerequisite>,
      schedule: (body.schedule ?? null) as FlagSchedule | null
    }, meta)
    if (!config) return fail(404, "flag.not_found", "flag not found")
    invalidateFlagSnapshotCache(targetEnv)
    logAdminMutation({
      op: "config",
      env: targetEnv,
      flagKey,
      revision: config.revision,
      enabled: config.enabled,
      rolloutPct: config.fallthrough.rollout?.percentage,
      actor: meta.actor,
      actorKind: meta.actorKind,
      reason: meta.reason
    })
    return json(200, { config })
  }

  // POST /internal/v1/flags/:key/rollout/:env — ergonomic shortcut for boolean rollouts
  const rolloutMatch = rest.match(/^rollout\/([^/]+)$/)
  if (rolloutMatch && method === "POST") {
    const targetEnv = rolloutMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    const meta = actorFrom(request, body)
    if (typeof meta === "string") return fail(400, "validation.invalid", meta)
    if (body.salt !== undefined && !isAsciiString(body.salt, 64)) return fail(400, "validation.invalid", "salt must be ASCII (1..64 chars)")
    if (body.percentage !== undefined && (typeof body.percentage !== "number" || !Number.isFinite(body.percentage) || body.percentage < 0 || body.percentage > 100)) {
      return fail(400, "validation.invalid", "percentage must be a finite number in [0, 100]")
    }
    const flag = await store.getFlag(flagKey)
    if (!flag) return fail(404, "flag.not_found", "flag not found")
    const cur = await store.getConfig(flagKey, targetEnv)
    const enabled = typeof body.enabled === "boolean" ? body.enabled : (cur?.enabled ?? true)
    let fallthrough: FlagServe = cur?.fallthrough ?? { rollout: { percentage: 0, onValue: true, offValue: false } }
    if (typeof body.percentage === "number") {
      fallthrough = {
        rollout: {
          percentage: body.percentage,
          onValue: body.onValue !== undefined ? (body.onValue as JsonValue) : true,
          offValue: body.offValue !== undefined ? (body.offValue as JsonValue) : (cur?.offValue ?? false),
          ...(typeof body.salt === "string" ? { salt: body.salt } : {})
        }
      }
    }
    const config = await store.upsertConfig(flagKey, targetEnv, {
      enabled,
      offValue: cur?.offValue ?? flag.defaultValue,
      bucketingUnit: isValidBucketingUnit(body.bucketingUnit) ? body.bucketingUnit : (cur?.bucketingUnit ?? "install_id"),
      salt: typeof body.salt === "string" ? body.salt : cur?.salt,
      rules: cur?.rules ?? [],
      fallthrough,
      prerequisites: cur?.prerequisites ?? [],
      schedule: cur?.schedule ?? null
    }, meta)
    invalidateFlagSnapshotCache(targetEnv)
    if (config) {
      logAdminMutation({
        op: "rollout",
        env: targetEnv,
        flagKey,
        revision: config.revision,
        enabled: config.enabled,
        rolloutPct: config.fallthrough.rollout?.percentage,
        actor: meta.actor,
        actorKind: meta.actorKind,
        reason: meta.reason
      })
    }
    return json(200, { config })
  }

  // PUT /internal/v1/flags/:key/overrides/:env
  const ovPutMatch = rest.match(/^overrides\/([^/]+)$/)
  if (ovPutMatch && method === "PUT") {
    const targetEnv = ovPutMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    if (!isValidSubjectType(body.subjectType)) return fail(400, "validation.invalid", "invalid subjectType")
    if (!isAsciiString(body.subjectId, 191)) return fail(400, "validation.invalid", "subjectId must be ASCII (1..191 chars)")
    if (body.variant !== undefined && body.variant !== null && !isAsciiString(body.variant, 64)) return fail(400, "validation.invalid", "variant must be ASCII (1..64 chars)")
    if (body.value === undefined) return fail(400, "validation.invalid", "value required")
    const reason = typeof body.reason === "string" ? body.reason.trim() : ""
    if (reason.length < 3 || reason.length > 256) return fail(400, "validation.invalid", "reason (3..256 chars) required")
    if (body.expiresAt !== undefined && body.expiresAt !== null && (typeof body.expiresAt !== "string" || Number.isNaN(Date.parse(body.expiresAt)))) {
      return fail(400, "validation.invalid", "expiresAt must be ISO-8601 or null")
    }
    const actor = headerActor(request, body)
    const override = await store.upsertOverride(flagKey, targetEnv, {
      subjectType: body.subjectType,
      subjectId: body.subjectId.trim(),
      value: body.value as JsonValue,
      variant: typeof body.variant === "string" ? body.variant : null,
      payload: body.payload !== undefined ? (body.payload as JsonValue) : null,
      reason,
      expiresAt: (body.expiresAt as string | null | undefined) ?? null
    }, actor)
    if (!override) return fail(404, "flag.not_found", "flag not found")
    invalidateFlagSnapshotCache(targetEnv)
    logAdminMutation({ op: "override_set", env: targetEnv, flagKey, subjectType: body.subjectType, actor, reason })
    return json(200, { override })
  }

  // DELETE /internal/v1/flags/:key/overrides/:env/:subjectType/:subjectId
  const ovDelMatch = rest.match(/^overrides\/([^/]+)\/([^/]+)\/(.+)$/)
  if (ovDelMatch && method === "DELETE") {
    const targetEnv = ovDelMatch[1]!
    const subjectType = ovDelMatch[2]!
    const subjectId = safeDecode(ovDelMatch[3]!)
    if (!subjectId || !isValidEnv(targetEnv) || !isValidSubjectType(subjectType)) return fail(400, "validation.invalid", "invalid env, subjectType, or subjectId")
    const deleted = await store.deleteOverride(flagKey, targetEnv, subjectType as SubjectType, subjectId)
    invalidateFlagSnapshotCache(targetEnv)
    if (deleted) logAdminMutation({ op: "override_delete", env: targetEnv, flagKey, subjectType, actor: headerActor(request) })
    return deleted ? json(200, { deleted: true }) : fail(404, "override.not_found", "override not found")
  }

  // GET /internal/v1/flags/:key/history/:env
  const histMatch = rest.match(/^history\/([^/]+)$/)
  if (histMatch && method === "GET") {
    const targetEnv = histMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const limit = Number(url.searchParams.get("limit") ?? 50)
    const revisions = await store.listHistory(flagKey, targetEnv, Number.isFinite(limit) ? limit : 50)
    return json(200, { flagKey, env: targetEnv, revisions })
  }

  // POST /internal/v1/flags/:key/rollback/:env
  const rbMatch = rest.match(/^rollback\/([^/]+)$/)
  if (rbMatch && method === "POST") {
    const targetEnv = rbMatch[1]!
    if (!isValidEnv(targetEnv)) return fail(400, "validation.invalid", "invalid env")
    const parsed = await readJson(request)
    if (!parsed.ok) return parsed.response
    const body = parsed.body
    const revision = Number(body.revision)
    if (!Number.isInteger(revision) || revision < 1) return fail(400, "validation.invalid", "positive integer revision required")
    const meta = actorFrom(request, body)
    if (typeof meta === "string") return fail(400, "validation.invalid", meta)
    const config = await store.rollbackConfig(flagKey, targetEnv, revision, meta)
    if (!config) return fail(404, "revision.not_found", `revision ${revision} not found`)
    invalidateFlagSnapshotCache(targetEnv)
    logAdminMutation({
      op: "rollback",
      env: targetEnv,
      flagKey,
      revision: config.revision,
      enabled: config.enabled,
      rolloutPct: config.fallthrough.rollout?.percentage,
      actor: meta.actor,
      actorKind: meta.actorKind,
      reason: meta.reason
    })
    return json(200, { config })
  }

  return fail(404, "not_found", "not found")
}

import type { Principal } from "@cmux/ownership"
import { authenticate } from "../auth.ts"
import type { Env } from "../env.ts"
import { readRawBody, timingSafeEqual } from "../ingress/verify.ts"
import { handleAdminFlags } from "./admin.ts"
import { evaluateAll } from "./evaluate.ts"
import {
  forwardEventsToPostHog,
  forwardExposuresToPostHog,
  MAX_EXPOSURE_BODY_BYTES,
  parseExposureBatch,
  parseProductEventBatch,
  safeAppVersion,
  safeChannel,
  safeCommit,
  safeId,
  safePlatform
} from "./exposures.ts"
import { readCompiledSnapshot, storeFromEnv } from "./store.ts"
import { activeFlagKeysFromMap, logEvaluate } from "./telemetry.ts"
import { envFromWorker, type EvaluationContext, type JsonValue } from "./types.ts"

/**
 * HTTP router for cmux-next feature flags (`backend/apps/api/src/feature-flags/`).
 *
 * Public client endpoints (zero DB queries on warm isolates):
 *   POST /v1/flags/evaluate       evaluate flags for client traits (+ verified bearer identity when signed in)
 *   GET  /v1/flags/evaluate       anonymous/query-param evaluation with exact result ETag + 304
 *   POST /v1/flags/exposures      lazy exposure batch forwarded non-blocking to PostHog `/batch/` + Axiom
 *   POST /v1/flags/events         closed-schema product funnel events enriched with active flags -> PostHog + Axiom
 *
 * Internal control-plane endpoints (`FEATURE_FLAGS_ADMIN_TOKEN`):
 *   /internal/v1/flags/*          CRUD, targeting rules, rollouts, overrides, segments, history, rollback, simulate, promote
 */

const MAX_EVAL_BODY_BYTES = 16 * 1024

const CORS: Record<string, string> = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "GET, POST, OPTIONS",
  "access-control-allow-headers": "Authorization, Content-Type, If-None-Match, X-Cmux-Client-Version",
  "access-control-expose-headers": "ETag, X-Cmux-Flags-Env"
}

const json = (status: number, body: unknown, extraHeaders: Record<string, string> = {}) =>
  Response.json(body, { status, headers: { "cache-control": "no-store", ...extraHeaders } })

const fail = (status: number, code: string, message: string, extraHeaders: Record<string, string> = {}) =>
  json(status, { error: { code, message } }, extraHeaders)

const checkAdmin = (env: Env, request: Request): boolean => {
  const want = env.FEATURE_FLAGS_ADMIN_TOKEN
  if (!want || want.length < 16) return false
  const h = request.headers.get("authorization") ?? ""
  if (!h.toLowerCase().startsWith("bearer ")) return false
  return timingSafeEqual(h.slice(7).trim(), want)
}

const optString = (v: unknown, max = 128): string | undefined =>
  typeof v === "string" && v.trim().length > 0 ? v.trim().slice(0, max) : undefined

const sanitizeTraits = (raw: unknown): Record<string, JsonValue> | undefined => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined
  const out: Record<string, JsonValue> = Object.create(null)
  let count = 0
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    if (count >= 32) break
    if (k.length === 0 || k.length > 64 || k === "__proto__" || k === "constructor" || k === "prototype") continue
    if (typeof v === "string") out[k] = v.slice(0, 256)
    else if (typeof v === "number" && Number.isFinite(v)) out[k] = v
    else if (typeof v === "boolean" || v === null) out[k] = v
    else continue
    count++
  }
  return count > 0 ? out : undefined
}

const resolveVerifiedPrincipal = async (env: Env, request: Request): Promise<Principal | undefined> => {
  const authHeader = request.headers.get("authorization") ?? ""
  const token = authHeader.toLowerCase().startsWith("bearer ") ? authHeader.slice(7).trim() : undefined
  return token ? await authenticate(env, token).catch(() => undefined) : undefined
}

const buildContextFromRequest = async (
  env: Env,
  request: Request,
  raw: Record<string, unknown>
): Promise<{ readonly evalCtx: EvaluationContext; readonly principal: Principal | undefined }> => {
  // Never trust client-claimed auth identity fields; resolve them only from a verified Bearer token.
  // Emails and email domains are populated only when verified (Principal.email_verified === true).
  const principal = await resolveVerifiedPrincipal(env, request)
  const verifiedEmail = principal?.email_verified === true && typeof principal.email === "string" && principal.email.trim().length > 0
    ? principal.email.trim()
    : undefined
  const verifiedDomain = principal?.kind === "install"
    ? principal.email_domain
    : principal?.email_verified === true
      ? (principal.email_domain ?? (verifiedEmail?.includes("@") ? verifiedEmail.split("@")[1]?.toLowerCase() : undefined))
      : undefined
  const cfCountry = optString((request as Request & { cf?: { country?: string } }).cf?.country, 8)?.toUpperCase()
  const installId = optString(raw.installId, 128)
  const rawDistinct = optString(raw.distinctId, 200)
  return {
    principal,
    evalCtx: {
      distinctId: rawDistinct ?? principal?.user ?? installId,
      installId,
      deviceId: optString(raw.deviceId, 128),
      userId: principal?.user,
      teamId: principal?.team,
      email: verifiedEmail,
      emailDomain: verifiedDomain,
      channel: optString(raw.channel, 32),
      platform: optString(raw.platform, 32),
      appVersion: optString(raw.appVersion, 64) ?? optString(request.headers.get("x-cmux-client-version"), 64),
      osVersion: optString(raw.osVersion, 64),
      country: cfCountry,
      cohort: optString(raw.cohort, 64),
      traits: sanitizeTraits(raw.traits)
    }
  }
}

const matchesEtag = (header: string | null, etag: string): boolean =>
  !!header && header.split(",").some((v) => v.trim().replace(/^W\//, "") === etag || v.trim() === "*")

const handleEvaluate = async (env: Env, request: Request): Promise<Response> => {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS })
  if (request.method !== "GET" && request.method !== "POST") return fail(405, "method.not_allowed", "GET or POST only", CORS)
  const startedAt = Date.now()
  const flagEnv = envFromWorker(env.ENVIRONMENT)
  let snapshot
  try {
    snapshot = await readCompiledSnapshot(env, flagEnv)
  } catch (err) {
    console.error(JSON.stringify({ msg: "feature_flags.snapshot_failed", env: flagEnv, error: String(err).slice(0, 200) }))
    return fail(503, "flags.unavailable", "feature flags store temporarily unavailable", CORS)
  }
  if (!snapshot) return fail(503, "flags.unavailable", "feature flags store unavailable", CORS)

  let rawBody: Record<string, unknown> = {}
  let keys: Array<string> | undefined
  if (request.method === "POST") {
    const raw = await readRawBody(request, MAX_EVAL_BODY_BYTES)
    if (!raw.ok) return fail(raw.status, "validation.too_large", raw.message, CORS)
    if (raw.text.trim().length > 0) {
      try {
        const parsed = JSON.parse(raw.text) as unknown
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return fail(400, "validation.invalid", "JSON object body required", CORS)
        rawBody = parsed as Record<string, unknown>
      } catch {
        return fail(400, "validation.invalid", "invalid JSON body", CORS)
      }
    }
    if (Array.isArray(rawBody.keys)) {
      keys = rawBody.keys.filter((k): k is string => typeof k === "string" && k.length <= 128).slice(0, 100)
    }
  } else {
    const u = new URL(request.url)
    rawBody = {
      distinctId: u.searchParams.get("distinctId") ?? undefined,
      installId: u.searchParams.get("installId") ?? undefined,
      crashInstallId: u.searchParams.get("crashInstallId") ?? undefined,
      commit: u.searchParams.get("commit") ?? undefined,
      deviceId: u.searchParams.get("deviceId") ?? undefined,
      channel: u.searchParams.get("channel") ?? undefined,
      platform: u.searchParams.get("platform") ?? undefined,
      appVersion: u.searchParams.get("appVersion") ?? undefined,
      osVersion: u.searchParams.get("osVersion") ?? undefined,
      cohort: u.searchParams.get("cohort") ?? undefined
    }
    const keysParam = u.searchParams.get("keys")
    if (keysParam) keys = keysParam.split(",").map((s) => s.trim()).filter(Boolean).slice(0, 100)
  }

  const { evalCtx, principal } = await buildContextFromRequest(env, request, rawBody)
  const hasBearer = !!(request.headers.get("authorization") ?? "").trim()
  const result = await evaluateAll(snapshot, evalCtx, { keys })
  const headers: Record<string, string> = {
    ...CORS,
    etag: result.etag,
    vary: "Authorization, X-Cmux-Client-Version",
    "x-cmux-flags-env": flagEnv,
    "x-content-type-options": "nosniff",
    "cache-control": request.method === "POST" || hasBearer ? "private, no-store" : "private, max-age=5"
  }
  const notModified = request.method === "GET" && !hasBearer && matchesEtag(request.headers.get("if-none-match"), result.etag)
  logEvaluate({
    env: flagEnv,
    ms: Date.now() - startedAt,
    flagCount: Object.keys(result.flags).length,
    activeFlags: activeFlagKeysFromMap(result.featureFlags),
    channel: safeChannel(evalCtx.channel),
    platform: safePlatform(evalCtx.platform),
    appVersion: safeAppVersion(evalCtx.appVersion),
    commit: safeCommit(rawBody.commit),
    installId: safeId(evalCtx.installId, 128),
    crashInstallId: safeId(rawBody.crashInstallId, 128),
    authenticated: Boolean(principal?.user),
    notModified
  })
  if (notModified) {
    return new Response(null, { status: 304, headers })
  }
  return Response.json(result, { status: 200, headers })
}

const handleExposures = async (env: Env, request: Request, ctx: ExecutionContext): Promise<Response> => {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS })
  if (request.method !== "POST") return fail(405, "method.not_allowed", "POST only", CORS)
  const raw = await readRawBody(request, MAX_EXPOSURE_BODY_BYTES)
  if (!raw.ok) return fail(raw.status, "validation.too_large", raw.message, CORS)
  let body: unknown
  try {
    body = JSON.parse(raw.text)
  } catch {
    return fail(400, "validation.invalid", "invalid JSON", CORS)
  }
  const parsed = parseExposureBatch(body)
  if (typeof parsed === "string") return fail(400, "validation.invalid", parsed, CORS)
  const principal = await resolveVerifiedPrincipal(env, request)
  const verified = principal ? { userId: principal.user, teamId: principal.team } : undefined
  ctx.waitUntil(forwardExposuresToPostHog(env, parsed, verified))
  return json(202, { accepted: parsed.exposures.length }, CORS)
}

const handleEvents = async (env: Env, request: Request, ctx: ExecutionContext): Promise<Response> => {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS })
  if (request.method !== "POST") return fail(405, "method.not_allowed", "POST only", CORS)
  const raw = await readRawBody(request, MAX_EXPOSURE_BODY_BYTES)
  if (!raw.ok) return fail(raw.status, "validation.too_large", raw.message, CORS)
  let body: unknown
  try {
    body = JSON.parse(raw.text)
  } catch {
    return fail(400, "validation.invalid", "invalid JSON", CORS)
  }
  const parsed = parseProductEventBatch(body)
  if (typeof parsed === "string") return fail(400, "validation.invalid", parsed, CORS)
  const principal = await resolveVerifiedPrincipal(env, request)
  const verified = principal ? { userId: principal.user, teamId: principal.team } : undefined
  ctx.waitUntil(forwardEventsToPostHog(env, parsed, verified))
  return json(202, { accepted: parsed.events.length }, CORS)
}

export const handleFeatureFlags = async (
  env: Env,
  request: Request,
  path: string,
  ctx: ExecutionContext
): Promise<Response> => {
  if (path === "/v1/flags/evaluate") return handleEvaluate(env, request)
  if (path === "/v1/flags/exposures") return handleExposures(env, request, ctx)
  if (path === "/v1/flags/events") return handleEvents(env, request, ctx)
  if (path === "/internal/v1/flags" || path.startsWith("/internal/v1/flags/")) {
    if (!checkAdmin(env, request)) return fail(401, "auth.invalid", "invalid admin token")
    const store = storeFromEnv(env)
    if (!store) return fail(503, "flags.unavailable", "PS_MYSQL binding is not configured")
    return handleAdminFlags(env, store, request, path)
  }
  return fail(404, "not_found", "not found")
}

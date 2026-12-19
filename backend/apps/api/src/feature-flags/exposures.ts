import type { Env } from "../env.ts"
import {
  activeFlagKeysFromMap,
  logExposureBatch,
  logPostHogForwardFailure,
  logProductEventBatch
} from "./telemetry.ts"
import { envFromWorker, type JsonValue } from "./types.ts"

/**
 * PostHog + Axiom analytics bridge for self-hosted cmux-next feature flags.
 *
 * 1. `POST /v1/flags/exposures` — lazy `$feature_flag_called` exposures emitted only when a flag is
 *    actually consulted/rendered (never at prefetch).
 * 2. `POST /v1/flags/events` — closed-schema product funnel events (e.g. onboarding stages & CTAs)
 *    enriched with every active `$feature/<key>` + `$active_feature_flags` + Sentry `crash_install_id`
 *    + `commit` + server-verified Stack `user_id` (plus `$identify` to merge anonymous `inst_*`
 *    profiles into signed-in `user_*` profiles in PostHog).
 *
 * Every batch also emits a structured JSON summary to Cloudflare Workers Logs -> Axiom.
 */

/** Public cmux PostHog project 244066 ingestion key (same key shipped in web and optchat-chief). */
const DEFAULT_POSTHOG_PROJECT_KEY = "phc_opOVu7oFzR9wD3I6ZahFGOV2h3mqGpl5EHyQvmHciDP"
const DEFAULT_POSTHOG_HOST = "https://us.i.posthog.com"
const MAX_EXPOSURES_PER_BATCH = 50
const MAX_EVENTS_PER_BATCH = 50
const MAX_FLAGS_MAP_ENTRIES = 64
export const MAX_EXPOSURE_BODY_BYTES = 32 * 1024

const FLAG_KEY_TOKEN_RE = /^[a-z0-9][a-z0-9-]{0,127}$/
const EVENT_PROP_TOKEN_RE = /^[a-zA-Z0-9._-]{1,64}$/
const COMMIT_RE = /^[a-fA-F0-9]{7,40}$/
const UUID_OR_ID_RE = /^[a-zA-Z0-9._-]{1,128}$/
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const APP_VERSION_RE = /^[0-9a-zA-Z._+-]{1,48}$/

const ALLOWED_CHANNELS: ReadonlySet<string> = new Set(["dev", "nightly", "rc", "stable", "beta", "canary", "test"])
const ALLOWED_PLATFORMS: ReadonlySet<string> = new Set(["macos", "ios", "linux", "windows", "web"])
const ALLOWED_EXPOSURE_REASONS: ReadonlySet<string> = new Set([
  "override",
  "rule_match",
  "fallthrough",
  "disabled",
  "prerequisite_failed",
  "schedule_inactive",
  "archived",
  "not_found",
  "default",
  "local_override"
])

export const ALLOWED_PRODUCT_EVENTS = [
  "onboarding_started",
  "onboarding_stage_viewed",
  "onboarding_cta_clicked",
  "onboarding_finished"
] as const
export type AllowedProductEvent = (typeof ALLOWED_PRODUCT_EVENTS)[number]

const ALLOWED_PRODUCT_EVENT_SET: ReadonlySet<string> = new Set(ALLOWED_PRODUCT_EVENTS)
const ALLOWED_STAGES: ReadonlySet<string> = new Set([
  "splash",
  "tour",
  "agents",
  "permissions",
  "mobile_qr",
  "import_data",
  "personalize",
  "pricing_wall",
  "cloud",
  "welcome_card"
])
const ALLOWED_ACTIONS: ReadonlySet<string> = new Set(["continue", "skip", "open_billing", "cmux_sign_in"])
const ALLOWED_PLANS: ReadonlySet<string> = new Set(["default", "free", "go", "plus", "pro", "max", "team", "enterprise"])

export interface VerifiedIdentity {
  readonly userId?: string
  readonly teamId?: string
}

export interface ExposureItem {
  readonly key: string
  readonly value: boolean | number | string | null
  readonly variant?: string
  readonly revision?: number
  readonly reason?: string
  readonly timestamp?: string
  readonly uuid?: string
}

export interface ExposureBatchRequest {
  readonly distinctId: string
  readonly installId?: string
  readonly crashInstallId?: string
  readonly commit?: string
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly flags?: Readonly<Record<string, JsonValue>>
  readonly exposures: ReadonlyArray<ExposureItem>
}

export interface ProductEventItem {
  readonly event: AllowedProductEvent
  readonly properties: Readonly<Record<string, string | number | boolean>>
  readonly timestamp?: string
  readonly uuid?: string
}

export interface ProductEventBatchRequest {
  readonly distinctId: string
  readonly installId?: string
  readonly crashInstallId?: string
  readonly commit?: string
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly flags?: Readonly<Record<string, JsonValue>>
  readonly events: ReadonlyArray<ProductEventItem>
}

const safeToken = (v: unknown, max = 128): string | undefined =>
  typeof v === "string" && v.trim().length > 0 ? v.trim().slice(0, max) : undefined

export const safeId = (v: unknown, max = 128): string | undefined => {
  const s = safeToken(v, max)
  return s && UUID_OR_ID_RE.test(s) ? s : undefined
}

export const safeCommit = (v: unknown): string | undefined => {
  const s = safeToken(v, 40)
  return s && COMMIT_RE.test(s) ? s.slice(0, 12).toLowerCase() : undefined
}

export const safeChannel = (v: unknown): string | undefined => {
  const s = safeToken(v, 32)?.toLowerCase()
  return s && ALLOWED_CHANNELS.has(s) ? s : undefined
}

export const safePlatform = (v: unknown): string | undefined => {
  const s = safeToken(v, 32)?.toLowerCase()
  return s && ALLOWED_PLATFORMS.has(s) ? s : undefined
}

export const safeAppVersion = (v: unknown): string | undefined => {
  const s = safeToken(v, 48)
  return s && APP_VERSION_RE.test(s) ? s : undefined
}

const safeUuid = (v: unknown): string | undefined => {
  const s = safeToken(v, 64)
  return s && UUID_RE.test(s) ? s.toLowerCase() : undefined
}

/** Keeps anonymous PostHog distinct_ids in an anonymous namespace so unauthenticated callers can never forge `user_*` profiles. */
const toAnonymousDistinctId = (raw: string): string =>
  raw.startsWith("inst_") || raw.startsWith("anon_") ? raw : `anon_${raw}`

const sanitizePrimitiveFlagValue = (v: unknown): boolean | number | string | null | undefined => {
  if (typeof v === "boolean" || v === null) return v
  if (typeof v === "number" && Number.isFinite(v)) return v
  if (typeof v === "string") {
    const trimmed = v.trim()
    if (trimmed.length > 0 && EVENT_PROP_TOKEN_RE.test(trimmed)) return trimmed
  }
  return undefined
}

const sanitizeFlagMap = (raw: unknown): Record<string, JsonValue> | undefined => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined
  const out: Record<string, JsonValue> = Object.create(null)
  let count = 0
  for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
    if (count >= MAX_FLAGS_MAP_ENTRIES) break
    if (!FLAG_KEY_TOKEN_RE.test(k)) continue
    const clean = sanitizePrimitiveFlagValue(v)
    if (clean === undefined || clean === null) continue
    out[k] = clean
    count++
  }
  return count > 0 ? out : undefined
}

const sanitizeEventProperties = (raw: unknown): Record<string, string | number | boolean> => {
  const out: Record<string, string | number | boolean> = {}
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return out
  const rec = raw as Record<string, unknown>

  const stage = safeToken(rec.stage, 32)?.toLowerCase()
  if (stage && ALLOWED_STAGES.has(stage)) out.stage = stage
  const action = safeToken(rec.action, 32)?.toLowerCase()
  if (action && ALLOWED_ACTIONS.has(action)) out.action = action
  const plan = safeToken(rec.plan, 32)?.toLowerCase()
  if (plan && ALLOWED_PLANS.has(plan)) out.plan = plan

  for (const boolKey of ["completed", "reopened"] as const) {
    const rawVal = rec[boolKey]
    if (typeof rawVal === "boolean") out[boolKey] = rawVal
    else if (rawVal === "true") out[boolKey] = true
    else if (rawVal === "false") out[boolKey] = false
  }
  const stageCount = rec.active_stage_count
  if (typeof stageCount === "number" && Number.isInteger(stageCount) && stageCount >= 0 && stageCount <= 32) {
    out.active_stage_count = stageCount
  } else if (typeof stageCount === "string" && /^\d{1,2}$/.test(stageCount.trim())) {
    const parsed = Number.parseInt(stageCount.trim(), 10)
    if (parsed >= 0 && parsed <= 32) out.active_stage_count = parsed
  }
  return out
}

export const parseExposureBatch = (raw: unknown): ExposureBatchRequest | string => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "body must be a JSON object"
  const b = raw as Record<string, unknown>
  const distinctId = safeId(b.distinctId, 128)
  if (!distinctId) return "distinctId is required and must be an ASCII identifier"
  if (!Array.isArray(b.exposures) || b.exposures.length === 0) return "exposures must be a non-empty array"
  if (b.exposures.length > MAX_EXPOSURES_PER_BATCH) return `at most ${MAX_EXPOSURES_PER_BATCH} exposures per batch`
  const exposures: Array<ExposureItem> = []
  for (const item of b.exposures) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return "each exposure must be an object"
    const rec = item as Record<string, unknown>
    const key = safeToken(rec.key, 128)
    if (!key || !FLAG_KEY_TOKEN_RE.test(key)) return "exposure.key must be a valid flag key"
    const value = sanitizePrimitiveFlagValue(rec.value)
    if (value === undefined) return "exposure.value must be a boolean, finite number, token string, or null"
    const variantRaw = safeToken(rec.variant, 64)
    const variant = variantRaw && EVENT_PROP_TOKEN_RE.test(variantRaw) ? variantRaw : undefined
    const reasonRaw = safeToken(rec.reason, 32)
    const reason = reasonRaw && ALLOWED_EXPOSURE_REASONS.has(reasonRaw) ? reasonRaw : undefined
    exposures.push({
      key,
      value,
      variant,
      revision: typeof rec.revision === "number" && Number.isInteger(rec.revision) && rec.revision >= 0 ? rec.revision : undefined,
      reason,
      timestamp: typeof rec.timestamp === "string" && !Number.isNaN(Date.parse(rec.timestamp)) ? rec.timestamp : undefined,
      uuid: safeUuid(rec.uuid)
    })
  }
  return {
    distinctId,
    installId: safeId(b.installId, 128),
    crashInstallId: safeId(b.crashInstallId, 128),
    commit: safeCommit(b.commit),
    channel: safeChannel(b.channel),
    platform: safePlatform(b.platform),
    appVersion: safeAppVersion(b.appVersion),
    flags: sanitizeFlagMap(b.flags),
    exposures
  }
}

export const parseProductEventBatch = (raw: unknown): ProductEventBatchRequest | string => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "body must be a JSON object"
  const b = raw as Record<string, unknown>
  const distinctId = safeId(b.distinctId, 128)
  if (!distinctId) return "distinctId is required and must be an ASCII identifier"
  if (!Array.isArray(b.events) || b.events.length === 0) return "events must be a non-empty array"
  if (b.events.length > MAX_EVENTS_PER_BATCH) return `at most ${MAX_EVENTS_PER_BATCH} events per batch`
  const events: Array<ProductEventItem> = []
  for (const item of b.events) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return "each event must be an object"
    const rec = item as Record<string, unknown>
    const eventName = safeToken(rec.event, 64)
    if (!eventName || !ALLOWED_PRODUCT_EVENT_SET.has(eventName)) {
      return "unsupported product event"
    }
    events.push({
      event: eventName as AllowedProductEvent,
      properties: sanitizeEventProperties(rec.properties),
      timestamp: typeof rec.timestamp === "string" && !Number.isNaN(Date.parse(rec.timestamp)) ? rec.timestamp : undefined,
      uuid: safeUuid(rec.uuid)
    })
  }
  return {
    distinctId,
    installId: safeId(b.installId, 128),
    crashInstallId: safeId(b.crashInstallId, 128),
    commit: safeCommit(b.commit),
    channel: safeChannel(b.channel),
    platform: safePlatform(b.platform),
    appVersion: safeAppVersion(b.appVersion),
    flags: sanitizeFlagMap(b.flags),
    events
  }
}

const buildSharedProperties = (
  meta: {
    readonly distinctId: string
    readonly installId?: string
    readonly crashInstallId?: string
    readonly commit?: string
    readonly channel?: string
    readonly platform?: string
    readonly appVersion?: string
    readonly flags?: Readonly<Record<string, JsonValue>>
  },
  envName: string,
  verified?: VerifiedIdentity
): {
  readonly distinctId: string
  readonly anonDistinctId?: string
  readonly properties: Record<string, unknown>
} => {
  const verifiedUserId = verified?.userId
  const anonDistinctId = toAnonymousDistinctId(meta.installId ?? meta.distinctId)
  const effectiveDistinctId = verifiedUserId ?? anonDistinctId
  const flagProps: Record<string, unknown> = {}
  if (meta.flags) {
    for (const [k, v] of Object.entries(meta.flags)) {
      flagProps[`$feature/${k}`] = v
    }
    flagProps.$active_feature_flags = activeFlagKeysFromMap(meta.flags)
  }
  const properties: Record<string, unknown> = {
    $geoip_disable: true,
    $lib: "cmux-next-flags",
    product: "cmux-next",
    environment: envName,
    authenticated: Boolean(verifiedUserId),
    ...(verifiedUserId ? { user_id: verifiedUserId } : {}),
    ...(verified?.teamId ? { team_id: verified.teamId } : {}),
    ...(meta.installId ? { install_id: meta.installId } : {}),
    ...(meta.crashInstallId ? { crash_install_id: meta.crashInstallId } : {}),
    ...(meta.commit ? { commit: meta.commit } : {}),
    ...(meta.channel ? { channel: meta.channel } : {}),
    ...(meta.platform ? { platform: meta.platform } : {}),
    ...(meta.appVersion ? { app_version: meta.appVersion } : {}),
    ...flagProps
  }
  return {
    distinctId: effectiveDistinctId,
    anonDistinctId: verifiedUserId ? anonDistinctId : undefined,
    properties
  }
}

const identifyEventIfVerified = (
  distinctId: string,
  anonDistinctId: string | undefined,
  envName: string
): ReadonlyArray<Record<string, unknown>> =>
  anonDistinctId && anonDistinctId !== distinctId
    ? [{
        event: "$identify",
        distinct_id: distinctId,
        properties: {
          $anon_distinct_id: anonDistinctId,
          $geoip_disable: true,
          $lib: "cmux-next-flags",
          product: "cmux-next",
          environment: envName
        }
      }]
    : []

export const buildPostHogBatchPayload = (
  batch: ExposureBatchRequest,
  envName: string,
  apiKey: string,
  verified?: VerifiedIdentity
): { readonly api_key: string; readonly batch: ReadonlyArray<Record<string, unknown>> } => {
  const { distinctId, anonDistinctId, properties: shared } = buildSharedProperties(batch, envName, verified)
  const events = batch.exposures.map((ex) => {
    const responseVal = ex.variant ?? (typeof ex.value === "boolean" || typeof ex.value === "string" ? ex.value : JSON.stringify(ex.value))
    return {
      event: "$feature_flag_called",
      distinct_id: distinctId,
      ...(ex.timestamp ? { timestamp: ex.timestamp } : {}),
      ...(ex.uuid ? { uuid: ex.uuid } : {}),
      properties: {
        ...shared,
        $feature_flag: ex.key,
        $feature_flag_response: responseVal,
        [`$feature/${ex.key}`]: responseVal,
        ...(ex.revision !== undefined ? { $feature_flag_version: ex.revision } : {}),
        ...(ex.reason ? { $feature_flag_reason: ex.reason } : {})
      }
    }
  })
  return { api_key: apiKey, batch: [...identifyEventIfVerified(distinctId, anonDistinctId, envName), ...events] }
}

export const buildPostHogEventsBatchPayload = (
  batch: ProductEventBatchRequest,
  envName: string,
  apiKey: string,
  verified?: VerifiedIdentity
): { readonly api_key: string; readonly batch: ReadonlyArray<Record<string, unknown>> } => {
  const { distinctId, anonDistinctId, properties: shared } = buildSharedProperties(batch, envName, verified)
  const events = batch.events.map((ev) => ({
    event: ev.event,
    distinct_id: distinctId,
    ...(ev.timestamp ? { timestamp: ev.timestamp } : {}),
    ...(ev.uuid ? { uuid: ev.uuid } : {}),
    properties: {
      ...shared,
      ...ev.properties
    }
  }))
  return { api_key: apiKey, batch: [...identifyEventIfVerified(distinctId, anonDistinctId, envName), ...events] }
}

const postToPostHog = async (
  env: Env,
  kind: "exposures" | "events",
  count: number,
  payload: { readonly api_key: string; readonly batch: ReadonlyArray<Record<string, unknown>> },
  fetcher: typeof fetch
): Promise<{ forwarded: boolean; count: number }> => {
  const envName = envFromWorker(env.ENVIRONMENT)
  if (env.ENVIRONMENT === "test" && !env.POSTHOG_HOST) {
    return { forwarded: false, count }
  }
  const host = (env.POSTHOG_HOST?.trim() || DEFAULT_POSTHOG_HOST).replace(/\/$/, "")
  try {
    const res = await fetcher(`${host}/batch/`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(4_000)
    })
    if (!res.ok) {
      logPostHogForwardFailure({ env: envName, kind, count, status: res.status })
    }
    return { forwarded: res.ok, count }
  } catch (err) {
    logPostHogForwardFailure({ env: envName, kind, count, error: String(err) })
    return { forwarded: false, count }
  }
}

/** Non-blocking PostHog `/batch/` + Axiom exposure forwarder; never throws on network issues. */
export const forwardExposuresToPostHog = async (
  env: Env,
  batch: ExposureBatchRequest,
  verified?: VerifiedIdentity,
  fetcher: typeof fetch = fetch
): Promise<{ forwarded: boolean; count: number }> => {
  const envName = envFromWorker(env.ENVIRONMENT)
  logExposureBatch({
    env: envName,
    count: batch.exposures.length,
    flags: batch.exposures.map((ex) => ({
      key: ex.key,
      value: ex.value,
      revision: ex.revision,
      reason: ex.reason
    })),
    activeFlags: activeFlagKeysFromMap(batch.flags),
    channel: batch.channel,
    platform: batch.platform,
    appVersion: batch.appVersion,
    commit: batch.commit,
    installId: batch.installId,
    crashInstallId: batch.crashInstallId,
    authenticated: Boolean(verified?.userId)
  })
  const apiKey = env.POSTHOG_PROJECT_KEY?.trim() || DEFAULT_POSTHOG_PROJECT_KEY
  const payload = buildPostHogBatchPayload(batch, envName, apiKey, verified)
  return postToPostHog(env, "exposures", batch.exposures.length, payload, fetcher)
}

/** Non-blocking PostHog `/batch/` + Axiom closed-schema product event forwarder; never throws. */
export const forwardEventsToPostHog = async (
  env: Env,
  batch: ProductEventBatchRequest,
  verified?: VerifiedIdentity,
  fetcher: typeof fetch = fetch
): Promise<{ forwarded: boolean; count: number }> => {
  const envName = envFromWorker(env.ENVIRONMENT)
  logProductEventBatch({
    env: envName,
    count: batch.events.length,
    events: batch.events.map((ev) => ({
      event: ev.event,
      properties: ev.properties
    })),
    activeFlags: activeFlagKeysFromMap(batch.flags),
    channel: batch.channel,
    platform: batch.platform,
    appVersion: batch.appVersion,
    commit: batch.commit,
    installId: batch.installId,
    crashInstallId: batch.crashInstallId,
    authenticated: Boolean(verified?.userId)
  })
  const apiKey = env.POSTHOG_PROJECT_KEY?.trim() || DEFAULT_POSTHOG_PROJECT_KEY
  const payload = buildPostHogEventsBatchPayload(batch, envName, apiKey, verified)
  return postToPostHog(env, "events", batch.events.length, payload, fetcher)
}

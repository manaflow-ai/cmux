import type { Env } from "../env.ts"
import { envFromWorker, type JsonValue } from "./types.ts"

/**
 * PostHog exposure bridge for self-hosted cmux-next feature flags.
 *
 * Clients fire lazy exposures only when a flag is actually consulted/rendered (never at prefetch),
 * so PostHog funnels, retention, and experiment calculators break down cleanly by `$feature/<key>`
 * and `$feature_flag_called` without paying PostHog for flag evaluation requests.
 */

/** Public cmux PostHog project 244066 ingestion key (same key shipped in web and optchat-chief). */
const DEFAULT_POSTHOG_PROJECT_KEY = "phc_opOVu7oFzR9wD3I6ZahFGOV2h3mqGpl5EHyQvmHciDP"
const DEFAULT_POSTHOG_HOST = "https://us.i.posthog.com"
const MAX_EXPOSURES_PER_BATCH = 50
export const MAX_EXPOSURE_BODY_BYTES = 32 * 1024

export interface ExposureItem {
  readonly key: string
  readonly value: JsonValue
  readonly variant?: string
  readonly revision?: number
  readonly reason?: string
  readonly timestamp?: string
  readonly uuid?: string
}

export interface ExposureBatchRequest {
  readonly distinctId: string
  readonly installId?: string
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly exposures: ReadonlyArray<ExposureItem>
}

const safeToken = (v: unknown, max = 128): string | undefined =>
  typeof v === "string" && v.trim().length > 0 ? v.trim().slice(0, max) : undefined

export const parseExposureBatch = (raw: unknown): ExposureBatchRequest | string => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "body must be a JSON object"
  const b = raw as Record<string, unknown>
  const distinctId = safeToken(b.distinctId, 200)
  if (!distinctId) return "distinctId is required"
  if (!Array.isArray(b.exposures) || b.exposures.length === 0) return "exposures must be a non-empty array"
  if (b.exposures.length > MAX_EXPOSURES_PER_BATCH) return `at most ${MAX_EXPOSURES_PER_BATCH} exposures per batch`
  const exposures: Array<ExposureItem> = []
  for (const item of b.exposures) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return "each exposure must be an object"
    const rec = item as Record<string, unknown>
    const key = safeToken(rec.key, 128)
    if (!key) return "exposure.key is required"
    if (rec.value === undefined) return "exposure.value is required"
    exposures.push({
      key,
      value: rec.value as JsonValue,
      variant: safeToken(rec.variant, 64),
      revision: typeof rec.revision === "number" && Number.isFinite(rec.revision) ? rec.revision : undefined,
      reason: safeToken(rec.reason, 32),
      timestamp: typeof rec.timestamp === "string" && !Number.isNaN(Date.parse(rec.timestamp)) ? rec.timestamp : undefined,
      uuid: safeToken(rec.uuid, 64)
    })
  }
  return {
    distinctId,
    installId: safeToken(b.installId, 128),
    channel: safeToken(b.channel, 32),
    platform: safeToken(b.platform, 32),
    appVersion: safeToken(b.appVersion, 64),
    exposures
  }
}

export const buildPostHogBatchPayload = (
  batch: ExposureBatchRequest,
  envName: string,
  apiKey: string
): { readonly api_key: string; readonly batch: ReadonlyArray<Record<string, unknown>> } => {
  const shared: Record<string, unknown> = {
    $geoip_disable: true,
    $lib: "cmux-next-flags",
    product: "cmux-next",
    environment: envName,
    ...(batch.installId ? { install_id: batch.installId } : {}),
    ...(batch.channel ? { channel: batch.channel } : {}),
    ...(batch.platform ? { platform: batch.platform } : {}),
    ...(batch.appVersion ? { app_version: batch.appVersion } : {})
  }
  const events = batch.exposures.map((ex) => {
    const responseVal = ex.variant ?? (typeof ex.value === "boolean" || typeof ex.value === "string" ? ex.value : JSON.stringify(ex.value))
    return {
      event: "$feature_flag_called",
      distinct_id: batch.distinctId,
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
  return { api_key: apiKey, batch: events }
}

/** Non-blocking PostHog `/batch/` forwarder; never throws on network issues. */
export const forwardExposuresToPostHog = async (
  env: Env,
  batch: ExposureBatchRequest,
  fetcher: typeof fetch = fetch
): Promise<{ forwarded: boolean; count: number }> => {
  if (env.ENVIRONMENT === "test" && !env.POSTHOG_HOST) {
    return { forwarded: false, count: batch.exposures.length }
  }
  const apiKey = env.POSTHOG_PROJECT_KEY?.trim() || DEFAULT_POSTHOG_PROJECT_KEY
  const host = (env.POSTHOG_HOST?.trim() || DEFAULT_POSTHOG_HOST).replace(/\/$/, "")
  const payload = buildPostHogBatchPayload(batch, envFromWorker(env.ENVIRONMENT), apiKey)
  try {
    const res = await fetcher(`${host}/batch/`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(payload),
      signal: AbortSignal.timeout(4_000)
    })
    return { forwarded: res.ok, count: batch.exposures.length }
  } catch {
    return { forwarded: false, count: batch.exposures.length }
  }
}

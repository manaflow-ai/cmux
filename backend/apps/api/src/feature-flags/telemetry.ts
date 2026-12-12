import type { FlagEnv, JsonValue } from "./types.ts"

/**
 * Structured JSON telemetry for cmux-next feature flags.
 *
 * Cloudflare Workers Logs (`wrangler.jsonc` `observability.logs.destinations`) streams every
 * `console.log` / `console.warn` line directly into Axiom (`cmux-api-prod-logs` /
 * `cmux-api-staging-logs`), giving Axiom full correlation between flag rollouts, evaluations,
 * client exposures, onboarding funnel events, and PostHog forwarding health.
 *
 * Privacy contract: NEVER log bearer tokens, emails, user content, paths, or free-form text.
 */

const MAX_ACTIVE_FLAGS = 32
const MAX_REASON_LEN = 256

export type AdminMutationOp =
  | "create"
  | "patch"
  | "config"
  | "rollout"
  | "override_set"
  | "override_delete"
  | "segment_upsert"
  | "segment_delete"
  | "promote"
  | "rollback"

export interface AdminMutationLog {
  readonly op: AdminMutationOp
  readonly env: FlagEnv | "all"
  readonly flagKey?: string
  readonly segmentKey?: string
  readonly fromEnv?: FlagEnv
  readonly revision?: number
  readonly enabled?: boolean
  readonly rolloutPct?: number
  readonly subjectType?: string
  readonly actor: string
  readonly actorKind?: string
  readonly reason?: string
}

export interface EvaluateLog {
  readonly env: FlagEnv
  readonly ms: number
  readonly flagCount: number
  readonly activeFlags: ReadonlyArray<string>
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly commit?: string
  readonly installId?: string
  readonly crashInstallId?: string
  readonly authenticated: boolean
  readonly notModified: boolean
}

export interface ExposureSummaryLog {
  readonly env: FlagEnv
  readonly count: number
  readonly flags: ReadonlyArray<{
    readonly key: string
    readonly value: JsonValue
    readonly revision?: number
    readonly reason?: string
  }>
  readonly activeFlags: ReadonlyArray<string>
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly commit?: string
  readonly installId?: string
  readonly crashInstallId?: string
  readonly authenticated: boolean
}

export interface ProductEventSummaryLog {
  readonly env: FlagEnv
  readonly count: number
  readonly events: ReadonlyArray<{
    readonly event: string
    readonly properties: Readonly<Record<string, string | number | boolean>>
  }>
  readonly activeFlags: ReadonlyArray<string>
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly commit?: string
  readonly installId?: string
  readonly crashInstallId?: string
  readonly authenticated: boolean
}

export interface PostHogForwardFailureLog {
  readonly env: FlagEnv
  readonly kind: "exposures" | "events"
  readonly count: number
  readonly status?: number
  readonly error?: string
}

const emit = (level: "log" | "warn", payload: Record<string, unknown>): void => {
  const clean: Record<string, unknown> = {}
  for (const [k, v] of Object.entries(payload)) {
    if (v !== undefined) clean[k] = v
  }
  if (level === "warn") console.warn(JSON.stringify(clean))
  else console.log(JSON.stringify(clean))
}

/** Extracts sorted list of active flag keys (truthy boolean or non-empty string), capped for log safety. */
export const activeFlagKeysFromMap = (
  flags: Readonly<Record<string, JsonValue>> | undefined
): ReadonlyArray<string> => {
  if (!flags) return []
  const active: Array<string> = []
  for (const [k, v] of Object.entries(flags)) {
    if (v === true || (typeof v === "string" && v.length > 0)) {
      active.push(k)
    }
  }
  active.sort()
  return active.slice(0, MAX_ACTIVE_FLAGS)
}

export const logAdminMutation = (entry: AdminMutationLog): void => {
  emit("log", {
    msg: "feature_flags.admin.mutation",
    op: entry.op,
    env: entry.env,
    flag_key: entry.flagKey,
    segment_key: entry.segmentKey,
    from_env: entry.fromEnv,
    revision: entry.revision,
    enabled: entry.enabled,
    rollout_pct: entry.rolloutPct,
    subject_type: entry.subjectType,
    actor: entry.actor.slice(0, 128),
    actor_kind: entry.actorKind,
    reason: entry.reason ? entry.reason.slice(0, MAX_REASON_LEN) : undefined
  })
}

/**
 * Logs flag evaluation telemetry to Axiom.
 * Production samples at 1% (100% for slow evaluations > 250ms) to keep log volume bounded;
 * staging and development log 100%.
 */
export const logEvaluate = (entry: EvaluateLog, sampleRandom: () => number = Math.random): void => {
  if (entry.env === "production" && entry.ms <= 250 && sampleRandom() >= 0.01) {
    return
  }
  emit("log", {
    msg: "feature_flags.evaluate",
    env: entry.env,
    ms: entry.ms,
    flag_count: entry.flagCount,
    active_flags: entry.activeFlags.slice(0, MAX_ACTIVE_FLAGS),
    channel: entry.channel,
    platform: entry.platform,
    app_version: entry.appVersion,
    commit: entry.commit,
    install_id: entry.installId,
    crash_install_id: entry.crashInstallId,
    authenticated: entry.authenticated,
    not_modified: entry.notModified
  })
}

export const logExposureBatch = (entry: ExposureSummaryLog): void => {
  emit("log", {
    msg: "feature_flags.exposure",
    env: entry.env,
    count: entry.count,
    flags: entry.flags.slice(0, MAX_ACTIVE_FLAGS),
    active_flags: entry.activeFlags.slice(0, MAX_ACTIVE_FLAGS),
    channel: entry.channel,
    platform: entry.platform,
    app_version: entry.appVersion,
    commit: entry.commit,
    install_id: entry.installId,
    crash_install_id: entry.crashInstallId,
    authenticated: entry.authenticated
  })
}

export const logProductEventBatch = (entry: ProductEventSummaryLog): void => {
  emit("log", {
    msg: "feature_flags.event",
    env: entry.env,
    count: entry.count,
    events: entry.events.slice(0, MAX_ACTIVE_FLAGS),
    active_flags: entry.activeFlags.slice(0, MAX_ACTIVE_FLAGS),
    channel: entry.channel,
    platform: entry.platform,
    app_version: entry.appVersion,
    commit: entry.commit,
    install_id: entry.installId,
    crash_install_id: entry.crashInstallId,
    authenticated: entry.authenticated
  })
}

export const logPostHogForwardFailure = (entry: PostHogForwardFailureLog): void => {
  emit("warn", {
    msg: "feature_flags.posthog.forward_failed",
    env: entry.env,
    kind: entry.kind,
    count: entry.count,
    status: entry.status,
    error: entry.error ? entry.error.slice(0, 200) : undefined
  })
}

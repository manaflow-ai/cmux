import type { Caller } from "./auth.ts"
import { audienceOf, isTeamEmail } from "./connectivity-alerts.ts"
import type { Env } from "./env.ts"
import { userEmail } from "./stack.ts"
import appExit from "../../contract/telemetry/app_exit.json"
import connectionWindow from "../../contract/telemetry/connection_window.json"
import latencyWindow from "../../contract/telemetry/latency_window.json"
import launch from "../../contract/telemetry/launch.json"
import linkEvent from "../../contract/telemetry/link_event.json"
import metrickitDaily from "../../contract/telemetry/metrickit_daily.json"
import resourceWindow from "../../contract/telemetry/resource_window.json"
import timelineEvent from "../../contract/telemetry/timeline_event.json"
import usageWindow from "../../contract/telemetry/usage_window.json"
import workspaceListFetch from "../../contract/telemetry/workspace_list_fetch.json"

/**
 * `POST /v1/diagnostics/telemetry` (PROTOCOL.md "Telemetry", docs/OBSERVABILITY.md): validates a batch of the
 * phone's telemetry records against the field catalogs in `contract/telemetry/*.json`, drops what the catalogs
 * do not list, and exports the rest to Axiom. Fixed vocabulary only: a code, a number, a flag or a histogram;
 * text never passes, so nothing the phone says as free text can reach the dataset.
 */

// MARK: Catalogs

export type FieldSpec = { type: "code"; values?: ReadonlySet<string> } | { type: "number"; max?: number } | { type: "flag" } | { type: "histogram" }
export interface Catalog {
  readonly kind: string
  readonly fields: ReadonlyMap<string, FieldSpec>
}

/** Reads one catalog file; a malformed catalog fails when the Worker loads (and in the catalog test), never per request. */
export const compileCatalog = (raw: unknown): Catalog => {
  const file = raw as { kind?: unknown; fields?: Record<string, { type?: unknown; values?: unknown; max?: unknown }> }
  if (typeof file?.kind !== "string" || !/^[a-z][a-z0-9_]{0,39}$/.test(file.kind) || typeof file.fields !== "object" || file.fields === null) throw new Error("telemetry catalog: bad file")
  const fields = new Map<string, FieldSpec>()
  for (const [key, spec] of Object.entries(file.fields)) {
    if (!/^[a-z][a-z0-9_]{0,39}$/.test(key)) throw new Error(`telemetry catalog ${file.kind}: bad field name ${key}`)
    switch (spec?.type) {
      case "code":
        if (spec.values !== undefined && (!Array.isArray(spec.values) || spec.values.some((v) => typeof v !== "string"))) throw new Error(`telemetry catalog ${file.kind}.${key}: bad values`)
        fields.set(key, { type: "code", ...(spec.values ? { values: new Set(spec.values as Array<string>) } : {}) })
        break
      case "number":
        if (spec.max !== undefined && (typeof spec.max !== "number" || !Number.isFinite(spec.max))) throw new Error(`telemetry catalog ${file.kind}.${key}: bad max`)
        fields.set(key, { type: "number", ...(spec.max !== undefined ? { max: spec.max as number } : {}) })
        break
      case "flag":
      case "histogram":
        fields.set(key, { type: spec.type })
        break
      default:
        throw new Error(`telemetry catalog ${file.kind}.${key}: unknown type`)
    }
  }
  return { kind: file.kind, fields }
}

/** One import per catalog file; test/telemetry.test.ts fails when `contract/telemetry/` has a file that is not listed here. */
export const CATALOGS: ReadonlyMap<string, Catalog> = new Map(
  [appExit, connectionWindow, latencyWindow, launch, linkEvent, metrickitDaily, resourceWindow, timelineEvent, usageWindow, workspaceListFetch].map((raw) => {
    const c = compileCatalog(raw)
    return [c.kind, c] as const
  })
)

// MARK: Limits and shapes

/** What a batch may hold: signed in, and anonymous (a crash before sign-in; PROTOCOL.md "Telemetry"). */
export const LIMITS = {
  signedIn: { bytes: 64 * 1024, records: 100 },
  anonymous: { bytes: 8 * 1024, records: 20 }
} as const

/** The histogram bucket upper bounds of version 1 (LogHistogram.boundsV1); a test compares this with the Swift source. */
export const HISTOGRAM_BOUNDS_V1: ReadonlyArray<number> = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 30_000]
const CODE = /^[a-z0-9_-]{1,40}$/
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const WORD = /^[A-Za-z][A-Za-z0-9_-]{0,23}$/
const VERSION = /^[0-9A-Za-z][0-9A-Za-z.+_-]{0,31}$/
const MODEL = /^[A-Za-z0-9][A-Za-z0-9,._-]{0,31}$/
const OS = /^[0-9A-Za-z][0-9A-Za-z._-]{0,15}$/
const CHANNELS: ReadonlySet<string> = new Set(["dev", "nightly", "production"])
const MAX_WINDOW_MS = 30 * 86_400_000
const MAX_NUMBER = 2 ** 53

export interface ClientBlock {
  readonly install_id: string
  readonly session_id: string
  readonly client_channel: string
  readonly app_version: string
  readonly build: string
  readonly config: string
  readonly simulator: boolean
  readonly device_model: string
  readonly os_version: string
}

/** Why a record was refused: coarse on purpose, never the value. */
export type RejectReason = "bad_record" | "bad_id" | "duplicate_id" | "unknown_kind" | "bad_time" | "bad_window" | "bad_fields" | "unknown_field" | "bad_field_type" | "bad_code" | "out_of_range" | "bad_histogram" | "not_allowed"

export type Field = { type: "code"; value: string } | { type: "number"; value: number } | { type: "flag"; value: boolean } | { type: "histogram"; counts: ReadonlyArray<number>; max: number }
export interface ValidRecord {
  readonly id: string
  readonly kind: string
  readonly at: string
  readonly windowMs: number | null
  readonly fields: ReadonlyMap<string, Field>
}
export interface Rejected {
  readonly id: string | null
  readonly index: number
  readonly reason: RejectReason
}

/** A whole-request failure: the phone's request is refused (`status`), the body says which rule. */
export class TelemetryError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string
  ) {
    super(message)
  }
}

const isObject = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v)
const str = (v: unknown, re: RegExp): v is string => typeof v === "string" && re.test(v)

/** The client block, or 400: it names the install, so a batch without a valid one is not stored. */
export const parseClient = (raw: unknown): ClientBlock => {
  if (!isObject(raw)) throw new TelemetryError(400, "bad_request", "client block is required")
  const { install_id, session_id, channel, app_version, build, config, simulator, model, os } = raw
  if (!str(install_id, UUID) || !str(session_id, UUID)) throw new TelemetryError(400, "bad_request", "client.install_id and client.session_id must be UUIDs")
  if (typeof channel !== "string" || !CHANNELS.has(channel)) throw new TelemetryError(400, "bad_request", "client.channel must be dev, nightly or production")
  if (!str(app_version, VERSION) || !str(build, VERSION) || !str(config, WORD) || typeof simulator !== "boolean" || !str(model, MODEL) || !str(os, OS))
    throw new TelemetryError(400, "bad_request", "client block is malformed")
  return {
    install_id: install_id.toLowerCase(),
    session_id: session_id.toLowerCase(),
    client_channel: channel,
    app_version,
    build,
    config,
    simulator,
    device_model: model,
    os_version: os
  }
}

const parseField = (spec: FieldSpec, raw: unknown): Field | RejectReason => {
  switch (spec.type) {
    case "flag":
      return typeof raw === "boolean" ? { type: "flag", value: raw } : "bad_field_type"
    case "number":
      if (typeof raw !== "number") return "bad_field_type"
      return Number.isFinite(raw) && raw >= 0 && raw <= Math.min(spec.max ?? MAX_NUMBER, MAX_NUMBER) ? { type: "number", value: raw } : "out_of_range"
    case "code": {
      if (!isObject(raw)) return "bad_field_type"
      const keys = Object.keys(raw)
      if (keys.length !== 1 || keys[0] !== "code" || typeof raw.code !== "string") return "bad_field_type"
      if (!CODE.test(raw.code)) return "bad_code"
      return spec.values && !spec.values.has(raw.code) ? "bad_code" : { type: "code", value: raw.code }
    }
    case "histogram": {
      if (!isObject(raw)) return "bad_field_type"
      const keys = Object.keys(raw)
      const h = raw.histogram
      if (keys.length !== 1 || keys[0] !== "histogram" || !isObject(h)) return "bad_field_type"
      const { version, counts, max } = h
      if (version !== 1 || !Array.isArray(counts) || counts.length !== HISTOGRAM_BOUNDS_V1.length + 1) return "bad_histogram"
      if (!counts.every((c) => typeof c === "number" && Number.isInteger(c) && c >= 0 && c <= 0xffffffff)) return "bad_histogram"
      if (typeof max !== "number" || !Number.isFinite(max) || max < 0 || max > MAX_NUMBER) return "bad_histogram"
      return { type: "histogram", counts: counts as Array<number>, max }
    }
  }
}

/** One record against its kind's catalog: the record, or why it is refused. */
export const parseRecord = (raw: unknown): ValidRecord | { reason: RejectReason; id: string | null } => {
  if (!isObject(raw)) return { reason: "bad_record", id: null }
  const id = str(raw.id, UUID) ? raw.id.toLowerCase() : null
  const refuse = (reason: RejectReason) => ({ reason, id })
  if (!id) return refuse("bad_id")
  const catalog = typeof raw.kind === "string" ? CATALOGS.get(raw.kind) : undefined
  if (!catalog) return refuse("unknown_kind")
  if (typeof raw.at !== "string" || raw.at.length > 40 || !Number.isFinite(Date.parse(raw.at))) return refuse("bad_time")
  const at = new Date(raw.at).toISOString()
  let windowMs: number | null = null
  if (raw.window_ms !== undefined && raw.window_ms !== null) {
    if (typeof raw.window_ms !== "number" || !Number.isInteger(raw.window_ms) || raw.window_ms < 0 || raw.window_ms > MAX_WINDOW_MS) return refuse("bad_window")
    windowMs = raw.window_ms
  }
  if (!isObject(raw.fields)) return refuse("bad_fields")
  const fields = new Map<string, Field>()
  for (const [key, value] of Object.entries(raw.fields)) {
    const spec = catalog.fields.get(key)
    if (!spec) return refuse("unknown_field")
    const parsed = parseField(spec, value)
    if (typeof parsed === "string") return refuse(parsed)
    fields.set(key, parsed)
  }
  return { id, kind: catalog.kind, at, windowMs, fields }
}

export interface Batch {
  readonly client: ClientBlock
  readonly records: Array<ValidRecord>
  readonly rejected: Array<Rejected>
  /** Ids seen twice in this batch (the later one is dropped, not refused). */
  readonly duplicates: number
}

/** The envelope and every record. Throws `TelemetryError` for a whole-envelope failure; a bad record only lands in `rejected`. */
export const parseBatch = (body: unknown, caps: { readonly records: number }): Batch => {
  if (!isObject(body)) throw new TelemetryError(400, "bad_request", "body must be a JSON object")
  if (body.version !== 1) throw new TelemetryError(400, "unsupported_version", "version must be 1")
  const client = parseClient(body.client)
  if (!Array.isArray(body.records)) throw new TelemetryError(400, "bad_request", "records must be an array")
  if (body.records.length > caps.records) throw new TelemetryError(413, "too_many_records", `at most ${caps.records} records per batch`)
  const records: Array<ValidRecord> = []
  const rejected: Array<Rejected> = []
  const seen = new Set<string>()
  let duplicates = 0
  body.records.forEach((raw, index) => {
    const r = parseRecord(raw)
    if ("reason" in r) return void rejected.push({ id: r.id, index, reason: r.reason })
    if (seen.has(r.id)) return void duplicates++
    seen.add(r.id)
    records.push(r)
  })
  return { client, records, rejected, duplicates }
}

// MARK: Switches

export interface TelemetrySwitch {
  readonly enabled: boolean
  readonly sample_every: number
}

/** The remote kill switch and sample dial (`TELEMETRY_ENABLED`, `TELEMETRY_SAMPLE_EVERY`); `/v1/health` advertises them. */
export const telemetrySwitch = (env: Pick<Env, "TELEMETRY_ENABLED" | "TELEMETRY_SAMPLE_EVERY">): TelemetrySwitch => {
  const off = new Set(["false", "0", "off", "no"])
  const every = Number(env.TELEMETRY_SAMPLE_EVERY)
  return { enabled: !off.has((env.TELEMETRY_ENABLED ?? "true").trim().toLowerCase()), sample_every: Number.isInteger(every) && every >= 1 ? every : 1 }
}

// MARK: Audience

export type TelemetryAudience = "team" | "test"

const AUDIENCE_TTL_MS = 10 * 60_000
const audienceCache = new Map<string, { at: number; audience: TelemetryAudience | null }>()

/**
 * The account's audience, from the verified primary email Stack reports (never the body): `team` for a verified
 * team-domain account on a shipping build, `test` for a verified team-domain agent or service account, a
 * simulator or a Debug build (the same split as the connectivity alerts), none for everyone else. Cached per
 * isolate for ten minutes. Throws when Stack cannot answer, so the phone retries instead of losing the attribution.
 */
export const audienceFor = async (env: Env, caller: Caller, client: ClientBlock): Promise<TelemetryAudience | null> => {
  const key = `${caller.projectId}\u0000${caller.userId}\u0000${client.simulator}\u0000${client.config}`
  const hit = audienceCache.get(key)
  if (hit && Date.now() - hit.at < AUDIENCE_TTL_MS) return hit.audience
  const { email, verified } = await userEmail(env, caller)
  let audience: TelemetryAudience | null = null
  if (email && verified && isTeamEmail(email)) {
    const a = audienceOf(email, verified, { simulator: client.simulator, config: client.config }, env.CONNECTIVITY_ALERT_EXCLUDED_EMAILS)
    audience = a.route === "team" ? "team" : "test"
  }
  if (audienceCache.size > 1000) audienceCache.clear()
  audienceCache.set(key, { at: Date.now(), audience })
  return audience
}

// MARK: Axiom

// MARK: The verbose session timeline (docs/OBSERVABILITY.md "Session timeline")

/** The record kind of the verbose session timeline: accepted from ``timelineGrant`` accounts only. */
export const TIMELINE_KIND = "timeline_event"
/** The one email domain whose accounts may send a timeline (exactly this domain: no subdomain, no other team domain). */
export const TIMELINE_DOMAIN = "manaflow.ai"

export interface TimelineGrant {
  readonly granted: boolean
  /** Why not, as one word (never the email). */
  readonly why?: "disabled" | "unverified" | "not_manaflow" | "agent_account"
}

/**
 * `TIMELINE_ENABLED`: the timeline's own switch, apart from `TELEMETRY_ENABLED`. Unset, it is on everywhere but
 * production, where it stays off until the var says `true` (turning it on there is a decision, not a default).
 */
export const timelineEnabled = (env: Pick<Env, "TIMELINE_ENABLED" | "ENVIRONMENT" | "TELEMETRY_ENABLED">): boolean => {
  if (!telemetrySwitch({ TELEMETRY_ENABLED: env.TELEMETRY_ENABLED, TELEMETRY_SAMPLE_EVERY: undefined }).enabled) return false
  const value = (env.TIMELINE_ENABLED ?? "").trim().toLowerCase()
  if (value === "") return env.ENVIRONMENT !== "prod"
  return ["true", "1", "on", "yes"].includes(value)
}

const grantCache = new Map<string, { at: number; grant: TimelineGrant }>()

/**
 * Whether this account may send (and so should record) a verbose session timeline: its primary email, as Stack
 * reports it for the verified bearer, is verified and at manaflow.ai, and it is a person's account (the agent and
 * service accounts of the connectivity alerts are refused). Nothing the request body says is read. Cached per
 * isolate for ten minutes; throws when Stack cannot answer, so a caller never guesses.
 */
export const timelineGrant = async (env: Env, caller: Caller): Promise<TimelineGrant> => {
  if (!timelineEnabled(env)) return { granted: false, why: "disabled" }
  const key = `${caller.projectId}\u0000${caller.userId}`
  const hit = grantCache.get(key)
  if (hit && Date.now() - hit.at < AUDIENCE_TTL_MS) return hit.grant
  const { email, verified } = await userEmail(env, caller)
  let grant: TimelineGrant
  const at = email ? email.lastIndexOf("@") : -1
  if (!email || at <= 0 || email.slice(at + 1).trim().toLowerCase() !== TIMELINE_DOMAIN) grant = { granted: false, why: "not_manaflow" }
  else if (!verified) grant = { granted: false, why: "unverified" }
  else if (audienceOf(email, verified, { simulator: false, config: "AppStore" }, env.CONNECTIVITY_ALERT_EXCLUDED_EMAILS).route !== "team") grant = { granted: false, why: "agent_account" }
  else grant = { granted: true }
  if (grantCache.size > 1000) grantCache.clear()
  grantCache.set(key, { at: Date.now(), grant })
  return grant
}

/** `GET /v1/diagnostics/timeline`: what the phone and the Mac's phone host ask before recording anything. */
export const handleTimelineGrant = async (env: Env, caller: Caller): Promise<TelemetryResult> => {
  try {
    const grant = await timelineGrant(env, caller)
    return { status: 200, body: { granted: grant.granted, ...(grant.why ? { why: grant.why } : {}) } }
  } catch (e) {
    console.log(JSON.stringify({ msg: "timeline: user lookup failed", error: (e as Error)?.name ?? "error" }))
    throw new TelemetryError(502, "user_unavailable", "could not look up the account")
  }
}

/** Axiom's dataset for this Worker: `AXIOM_DATASET` when set, else by backend environment (not the app's channel). */
export const datasetFor = (env: Pick<Env, "ENVIRONMENT" | "AXIOM_DATASET">): string => {
  const configured = env.AXIOM_DATASET?.trim()
  if (configured && /^[A-Za-z0-9_-]{1,128}$/.test(configured)) return configured
  return env.ENVIRONMENT === "prod" ? "cmux-ios-telemetry-prod" : "cmux-ios-telemetry-preview"
}

/** Event keys the exporter sets itself. A catalog field with one of these names is exported as `field_<name>`. */
export const RESERVED_KEYS: ReadonlySet<string> = new Set([
  "_time",
  "at",
  "kind",
  "record_id",
  "window_ms",
  "install_id",
  "session_id",
  "client_channel",
  "app_version",
  "build",
  "config",
  "simulator",
  "device_model",
  "os_version",
  "received_at",
  "colo",
  "audience",
  "user_id",
  "api_version",
  "environment",
  "source",
  "auth"
])

/** An upper estimate of the `fraction` quantile: the bound of the bucket it falls in, the largest value for the overflow bucket. */
export const histogramQuantile = (counts: ReadonlyArray<number>, max: number, fraction: number): number | null => {
  const total = counts.reduce((a, b) => a + b, 0)
  if (total === 0) return null
  const rank = Math.max(1, Math.ceil(Math.min(Math.max(fraction, 0), 1) * total))
  let seen = 0
  for (let i = 0; i < counts.length; i++) {
    seen += counts[i]!
    if (seen >= rank) return i < HISTOGRAM_BOUNDS_V1.length ? HISTOGRAM_BOUNDS_V1[i]! : max
  }
  return max
}

export interface ServerFacts {
  readonly receivedAt: string
  readonly colo: string | null
  readonly audience: TelemetryAudience | null
  readonly userId: string | null
  readonly signedIn: boolean
}

/** One Axiom event per record: the fields flattened, the client block, and what only the server knows. */
export const flattenRecord = (env: Pick<Env, "API_VERSION" | "ENVIRONMENT">, client: ClientBlock, record: ValidRecord, server: ServerFacts): Record<string, unknown> => {
  const event: Record<string, unknown> = {}
  for (const [key, field] of record.fields) {
    const name = RESERVED_KEYS.has(key) ? `field_${key}` : key
    if (field.type === "histogram") {
      event[name] = [...field.counts]
      event[`${name}_count`] = field.counts.reduce((a, b) => a + b, 0)
      event[`${name}_max`] = field.max
      for (const [suffix, q] of [["p50", 0.5], ["p95", 0.95], ["p99", 0.99]] as const) {
        const value = histogramQuantile(field.counts, field.max, q)
        if (value !== null) event[`${name}_${suffix}`] = value
      }
    } else event[name] = field.value
  }
  return {
    ...event,
    _time: server.receivedAt,
    at: record.at,
    kind: record.kind,
    record_id: record.id,
    ...(record.windowMs !== null ? { window_ms: record.windowMs } : {}),
    ...client,
    received_at: server.receivedAt,
    ...(server.colo ? { colo: server.colo } : {}),
    ...(server.audience ? { audience: server.audience, ...(server.userId ? { user_id: server.userId } : {}) } : {}),
    auth: server.signedIn ? "bearer" : "anonymous",
    api_version: env.API_VERSION,
    environment: env.ENVIRONMENT,
    source: "client"
  }
}

/**
 * Sends the events to Axiom in one request. Never throws: a failure is logged (status only, never the body or the
 * token) and the events are dropped, so a bad Axiom day costs data, not requests or retry storms.
 */
export const exportEvents = async (env: Pick<Env, "ENVIRONMENT" | "AXIOM_DATASET" | "AXIOM_TOKEN">, events: ReadonlyArray<Record<string, unknown>>, fetcher: typeof fetch = fetch): Promise<boolean> => {
  if (!env.AXIOM_TOKEN || events.length === 0) return false
  try {
    const res = await fetcher(`https://api.axiom.co/v1/datasets/${encodeURIComponent(datasetFor(env))}/ingest`, {
      method: "POST",
      headers: { authorization: `Bearer ${env.AXIOM_TOKEN}`, "content-type": "application/json" },
      body: JSON.stringify(events),
      signal: AbortSignal.timeout(8_000)
    })
    await res.body?.cancel()
    if (!res.ok) {
      console.log(JSON.stringify({ msg: "telemetry export failed", status: res.status, events: events.length }))
      return false
    }
    return true
  } catch (e) {
    console.log(JSON.stringify({ msg: "telemetry export failed", error: (e as Error)?.name ?? "error", events: events.length }))
    return false
  }
}

// MARK: The route

export interface TelemetryResult {
  readonly status: number
  readonly body: Record<string, unknown>
}

const limited = async (binding: RateLimit | undefined, key: string) => {
  if (!binding) return
  const { success } = await binding.limit({ key })
  if (!success) throw new TelemetryError(429, "rate_limited", "too many telemetry uploads from this client")
}

/** The body, at most `max` bytes, parsed as JSON; 413 when larger, 400 when it is not JSON. */
const readBatch = async (req: Request, max: number): Promise<unknown> => {
  const declared = Number(req.headers.get("content-length"))
  if (Number.isFinite(declared) && declared > max) throw new TelemetryError(413, "payload_too_large", `at most ${max} bytes per batch`)
  const parts: Array<Uint8Array> = []
  let total = 0
  const reader = req.body?.getReader()
  while (reader) {
    const { done, value } = await reader.read()
    if (done) break
    total += value.byteLength
    if (total > max) {
      await reader.cancel()
      throw new TelemetryError(413, "payload_too_large", `at most ${max} bytes per batch`)
    }
    parts.push(value)
  }
  const bytes = new Uint8Array(total)
  let at = 0
  for (const part of parts) (bytes.set(part, at), (at += part.byteLength))
  try {
    return JSON.parse(new TextDecoder().decode(bytes))
  } catch {
    throw new TelemetryError(400, "bad_request", "body must be JSON")
  }
}

/**
 * The route, after authentication: `caller` and its owner key when the request carried a verified Stack bearer,
 * none for an anonymous batch. Throws `TelemetryError` for a refused request; the caller maps it to the error body.
 */
export const handleTelemetry = async (
  req: Request,
  env: Env,
  ctx: Pick<ExecutionContext, "waitUntil">,
  who: { readonly caller: Caller; readonly ownerKey: string } | undefined,
  colo: string | null
): Promise<TelemetryResult> => {
  const sw = telemetrySwitch(env)
  // The remote kill switch: the phone drops what it holds (a refused batch is not retried).
  if (!sw.enabled) return { status: 202, body: { accepted: 0, rejected: [], note: "telemetry_disabled" } }
  const caps = who ? LIMITS.signedIn : LIMITS.anonymous
  if (!who) await limited(env.TELEMETRY_IP_LIMIT, `ip:${req.headers.get("cf-connecting-ip") ?? "unknown"}`)
  const batch = parseBatch(await readBatch(req, caps.bytes), caps)
  await limited(env.TELEMETRY_LIMIT, `install:${batch.client.install_id}`)
  if (who) await limited(env.TELEMETRY_LIMIT, `user:${who.ownerKey}`)

  let audience: TelemetryAudience | null = null
  if (who && batch.records.length) {
    try {
      audience = await audienceFor(env, who.caller, batch.client)
    } catch (e) {
      console.log(JSON.stringify({ msg: "telemetry: user lookup failed", error: (e as Error)?.name ?? "error" }))
      throw new TelemetryError(502, "user_unavailable", "could not look up the account")
    }
  }

  // The verbose timeline is for verified manaflow.ai accounts only, whatever the phone believes: its records from
  // anyone else (or from no one) are refused here, before the dedupe store and the export, and never retried.
  if (batch.records.some((r) => r.kind === TIMELINE_KIND)) {
    let allowed = false
    if (who) {
      try {
        allowed = (await timelineGrant(env, who.caller)).granted
      } catch (e) {
        console.log(JSON.stringify({ msg: "telemetry: user lookup failed", error: (e as Error)?.name ?? "error" }))
        throw new TelemetryError(502, "user_unavailable", "could not look up the account")
      }
    }
    if (!allowed) {
      const kept: Array<ValidRecord> = []
      batch.records.forEach((r, index) => (r.kind === TIMELINE_KIND ? void batch.rejected.push({ id: r.id, index, reason: "not_allowed" }) : void kept.push(r)))
      batch.records.length = 0
      batch.records.push(...kept)
    }
  }

  const body = (extra: Record<string, unknown> = {}) => ({ accepted: batch.records.length + batch.duplicates, rejected: batch.rejected.map(({ id, reason }) => ({ id, reason })), ...extra })
  // No Axiom token (a dev stack): validate and answer, remember nothing.
  if (!env.AXIOM_TOKEN) return { status: 202, body: body({ note: "export_disabled" }) }

  let fresh = batch.records
  if (batch.records.length) {
    try {
      const claimed = new Set(await env.TELEMETRY_DEDUPE.get(env.TELEMETRY_DEDUPE.idFromName(batch.client.install_id)).claim(batch.records.map((r) => r.id)))
      fresh = batch.records.filter((r) => claimed.has(r.id))
    } catch (e) {
      // Not exporting is the safe answer: the phone retries, and nothing is counted twice.
      console.log(JSON.stringify({ msg: "telemetry: dedupe unavailable", error: (e as Error)?.name ?? "error" }))
      throw new TelemetryError(503, "dedupe_unavailable", "telemetry is busy")
    }
  }
  const server: ServerFacts = { receivedAt: new Date().toISOString(), colo, audience, userId: audience && who ? who.caller.userId : null, signedIn: !!who }
  if (fresh.length) ctx.waitUntil(exportEvents(env, fresh.map((r) => flattenRecord(env, batch.client, r, server))))
  return { status: 202, body: body({ duplicates: batch.records.length - fresh.length + batch.duplicates }) }
}

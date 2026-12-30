/**
 * Shared types, strict validators, typed errors, header helpers, and default-OFF feature gate
 * for the Cloud v3 "One Computer" resilient client transport (`cmux-acpmux-v3-mux`).
 */

export const CLOUD_V3_RESILIENT_TRANSPORT_ENV = "CLOUD_V3_RESILIENT_TRANSPORT"
export const DEFAULT_TAIL_LIMIT = 50
export const MAX_TAIL_LIMIT = 512
export const DEFAULT_SESSION_ID = "default"
export const MAX_V3_ID_LEN = 128

const V3_ID_PATTERN = /^[A-Za-z0-9._-]{1,128}$/
const TRUTHY_ENV = new Set(["1", "true", "yes", "on"])

/** Matches Rust `cmux_acpmux_v3_mux::client_ux::is_valid_client_msg_id` (`[A-Za-z0-9._-]{1,128}`), rejecting path-dot segments. */
export function isValidV3Id(value: string): boolean {
  if (value.length === 0 || value.length > MAX_V3_ID_LEN) return false
  if (value === "." || value === ".." || /^\.+$/.test(value)) return false
  return V3_ID_PATTERN.test(value)
}

export function assertValidV3Id(value: string, fieldName: string): void {
  if (!isValidV3Id(value)) {
    throw new RangeError(`invalid ${fieldName}: must match [A-Za-z0-9._-]{1,128} and must not be a dot segment`)
  }
}

export function assertNonNegativeSafeInt(value: number, fieldName: string): void {
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new RangeError(`invalid ${fieldName}: must be a non-negative safe integer`)
  }
}

export interface ResilientTransportGateOptions {
  /**
   * Explicit opt-in flag. Defaults to `false` so existing connections experience zero regressions.
   * When explicitly provided (`true` or `false`), it takes precedence over environment variables.
   */
  readonly resilientTransportEnabled?: boolean
  /** Optional environment map (defaults to `process.env` when running in Node/Bun). */
  readonly env?: Readonly<Record<string, string | undefined>>
}

function readRuntimeEnv(): Readonly<Record<string, string | undefined>> | undefined {
  const g = globalThis as { process?: { env?: Record<string, string | undefined> } }
  return g.process?.env
}

/**
 * Default-OFF feature gate for Cloud v3 resilient transport (`CLOUD_V3_RESILIENT_TRANSPORT` /
 * `resilientTransportEnabled: false`).
 */
export function isCloudV3ResilientTransportEnabled(options?: ResilientTransportGateOptions): boolean {
  if (typeof options?.resilientTransportEnabled === "boolean") {
    return options.resilientTransportEnabled
  }
  const env = options?.env ?? readRuntimeEnv()
  const raw = env?.[CLOUD_V3_RESILIENT_TRANSPORT_ENV]
  if (typeof raw !== "string") return false
  return TRUTHY_ENV.has(raw.trim().toLowerCase())
}

export class CloudV3FeatureDisabledError extends Error {
  readonly code = "cloud_v3_resilient_transport_disabled"
  constructor(
    message = `Cloud v3 resilient transport is disabled by default; set resilientTransportEnabled: true or ${CLOUD_V3_RESILIENT_TRANSPORT_ENV}=1 to opt in`
  ) {
    super(message)
    this.name = "CloudV3FeatureDisabledError"
  }
}

export class CloudV3HttpError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    readonly body: unknown,
    readonly retryable: boolean
  ) {
    super(`Cloud v3 mux HTTP ${status} (${code})`)
    this.name = "CloudV3HttpError"
  }
}

/** Fail-closed error raised on 409 `request_hash` mismatch or local `client_msg_id` payload reuse. */
export class IdempotencyConflictError extends CloudV3HttpError {
  constructor(
    readonly clientMsgId: string,
    readonly requestHash: string,
    body: unknown,
    message = `idempotency conflict for client_msg_id "${clientMsgId}": payload request_hash mismatch`
  ) {
    super(409, "idempotency_payload_mismatch", body, false)
    this.name = "IdempotencyConflictError"
    this.message = message
  }
}

/** Fail-closed error raised when the server or local guard rejects a stale/future fencing epoch. */
export class StaleFencingEpochError extends CloudV3HttpError {
  constructor(
    readonly attemptedEpoch: number,
    body: unknown,
    message = `stale or invalid fencing_epoch ${attemptedEpoch}`
  ) {
    super(409, "stale_fencing_epoch", body, false)
    this.name = "StaleFencingEpochError"
    this.message = message
  }
}

/**
 * Shared authentication, tenant, and fencing context for Cloud v3 Home endpoints.
 * Secrets are ALWAYS transmitted via HTTP headers, never query parameters.
 */
export interface CloudV3AuthContext {
  /** Base origin (e.g. `https://mux.cloud.cmux.dev`). */
  readonly baseUrl: string
  /** Target Home VM identifier (`[A-Za-z0-9._-]{1,128}`). */
  readonly vmId: string
  /** Tenant identifier (`[A-Za-z0-9._-]{1,128}`). */
  readonly tenantId: string
  /** Tenant/home bearer token supplier (sent in `Authorization: Bearer ...`, never in URLs). */
  readonly token: () => string | Promise<string>
  /**
   * Optional control-plane/hub bearer token supplier for `POST /v1/homes/{vm_id}/rpc`.
   * Defaults to `token` when omitted.
   */
  readonly rpcBearerToken?: () => string | Promise<string>
  /** Current monotonic fencing epoch supplier. */
  readonly fencingEpoch: () => number
  /** Injectable `fetch` implementation for testing or custom runtimes. */
  readonly fetch?: typeof fetch
}

export function normalizeBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/, "")
}

export function toWebSocketBaseUrl(baseUrl: string): string {
  const normalized = normalizeBaseUrl(baseUrl)
  if (normalized.startsWith("https://")) return `wss://${normalized.slice("https://".length)}`
  if (normalized.startsWith("http://")) return `ws://${normalized.slice("http://".length)}`
  return normalized
}

export async function buildV3Headers(
  ctx: CloudV3AuthContext,
  options: {
    readonly bearerOverride?: () => string | Promise<string>
    readonly fencingEpochOverride?: number
    readonly extra?: Readonly<Record<string, string>>
  } = {}
): Promise<Record<string, string>> {
  const token = await (options.bearerOverride ?? ctx.token)()
  const epoch = options.fencingEpochOverride ?? ctx.fencingEpoch()
  assertNonNegativeSafeInt(epoch, "fencingEpoch")
  return {
    authorization: `Bearer ${token}`,
    "x-cmux-tenant-id": ctx.tenantId,
    "x-cmux-fencing-epoch": String(epoch),
    ...options.extra
  }
}

export function isRetryableHttpStatus(status: number): boolean {
  return status === 408 || status === 429 || (status >= 500 && status <= 599)
}

export function extractErrorCode(body: unknown, fallback: string): string {
  if (body && typeof body === "object") {
    const rec = body as Record<string, unknown>
    if (typeof rec.error === "string" && rec.error.length > 0) return rec.error
    if (rec.error && typeof rec.error === "object") {
      const errObj = rec.error as Record<string, unknown>
      if (errObj.data && typeof errObj.data === "object") {
        const tag = (errObj.data as Record<string, unknown>).tag
        if (typeof tag === "string" && tag.length > 0) return tag
      }
      if (typeof errObj.message === "string" && errObj.message.length > 0) return errObj.message
    }
  }
  return fallback
}

export function isIdempotencyConflictBody(body: unknown): boolean {
  if (!body || typeof body !== "object") return false
  const rec = body as Record<string, unknown>
  if (rec.error === "idempotency_payload_mismatch") return true
  if (rec.error && typeof rec.error === "object") {
    const errObj = rec.error as Record<string, unknown>
    if (errObj.code === -32005) return true
    if (errObj.data && typeof errObj.data === "object") {
      const tag = (errObj.data as Record<string, unknown>).tag
      if (tag === "idempotency_payload_mismatch") return true
    }
    if (typeof errObj.message === "string" && errObj.message.toLowerCase().includes("idempotency")) {
      return true
    }
  }
  return false
}

export function isFencingEpochErrorBody(body: unknown): boolean {
  if (!body || typeof body !== "object") return false
  const rec = body as Record<string, unknown>
  if (rec.error === "stale_fencing_epoch" || rec.error === "invalid_fencing_epoch") return true
  if (rec.error && typeof rec.error === "object") {
    const errObj = rec.error as Record<string, unknown>
    if (errObj.data && typeof errObj.data === "object") {
      const tag = (errObj.data as Record<string, unknown>).tag
      if (tag === "stale_fencing_epoch" || tag === "invalid_fencing_epoch" || tag === "STALE_FENCING_EPOCH" || tag === "INVALID_FENCING_EPOCH") {
        return true
      }
    }
    if (typeof errObj.message === "string" && errObj.message.toLowerCase().includes("fencing epoch")) {
      return true
    }
  }
  return false
}

/** One seq-numbered frame from `SessionTailBuffer` (`/tail` or `/events`). */
export interface HomeTailFrame {
  readonly seq: number
  readonly ts_unix_ms: number
  readonly event: string
  readonly payload: unknown
}

/** Paginated response from `GET /v1/homes/{vm_id}/tail`. */
export interface HomeTailPage {
  readonly ok: true
  readonly vm_id: string
  readonly frames: readonly HomeTailFrame[]
  readonly oldest_seq: number
  readonly newest_seq: number
  readonly next_after_seq: number | null
  readonly next_before_seq: number | null
  readonly has_more_before: boolean
  readonly has_more_after: boolean
  readonly truncated: boolean
  readonly buffer_bytes: number
}

/** Payload emitted by `event: truncated` on `GET /v1/homes/{vm_id}/events`. */
export interface SseTruncatedEvent {
  readonly vm_id: string
  readonly requested_after_seq: number
  readonly oldest_seq: number
  readonly newest_seq: number
}

/** Minimal WebSocket subset required by the transport so browsers, Bun, and test fakes all work. */
export interface WebSocketLike {
  readonly readyState: number
  send(data: string | Uint8Array): void
  close(code?: number, reason?: string): void
  addEventListener(type: "open", listener: () => void): void
  addEventListener(type: "message", listener: (event: { readonly data: unknown }) => void): void
  addEventListener(type: "close", listener: (event: { readonly code?: number; readonly reason?: string }) => void): void
  addEventListener(type: "error", listener: (event?: unknown) => void): void
  removeEventListener?(type: "open", listener: () => void): void
  removeEventListener?(type: "message", listener: (event: { readonly data: unknown }) => void): void
  removeEventListener?(type: "close", listener: (event: { readonly code?: number; readonly reason?: string }) => void): void
  removeEventListener?(type: "error", listener: (event?: unknown) => void): void
  removeEventListener?(type: string, listener: (...args: Array<never>) => void): void
}

export type TransportMode =
  | "idle"
  | "connecting"
  | "wss"
  | "sse_fallback"
  | "reconnecting"
  | "captive_portal"
  | "closed"

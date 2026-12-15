import type { Env } from "./env.ts"
import type { PushEnvironment } from "./store-types.ts"

/**
 * Widget push (PROTOCOL.md "Widget push", `widget-push-v1`): the parsing, limits and read-key check of its routes.
 * The routes themselves are in src/index.ts, beside the push routes whose owner checks they share.
 */

/** Anything but `on` keeps every widget route answering 404 `widget_push.off`. */
export const widgetPushOn = (env: Pick<Env, "WIDGET_PUSH">) => env.WIDGET_PUSH === "on"

/** At most this many phones' boxes in one snapshot request; more phones send more requests with the same seq. */
export const MAX_WIDGET_BOXES = 8
/** base64url characters of one sealed slice. */
export const MAX_WIDGET_BOX_CHARS = 49152
/** The snapshot body: eight full boxes, their signatures and ids, and room for the JSON around them. */
export const MAX_WIDGET_SNAPSHOT_BYTES = MAX_WIDGET_BOXES * (MAX_WIDGET_BOX_CHARS + 256) + 1024
/** Per phone: no widget push sooner than this after the last one. */
export const WIDGET_PUSH_FLOOR_MS = 15_000
export const WIDGET_PUSH_URGENT_FLOOR_MS = 4_000
/** GET drops slices stored longer ago than this. */
export const WIDGET_SLICE_TTL_MS = 24 * 3600_000

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const APNS_TOKEN = /^[0-9a-f]{64,200}$/
const BASE64URL = /^[A-Za-z0-9_-]+$/
/** 32 bytes of SHA-256, base64url without padding. */
const SHA256_B64URL = /^[A-Za-z0-9_-]{43}$/
const SIG = /^[0-9a-f]{128}$/

export interface WidgetRegistration {
  readonly token: string
  readonly environment: PushEnvironment
  readonly topic: string
  readonly readKeyHash: string
}

/** The PUT widget-push body, or why it is refused. `development` is stored as the sandbox environment. */
export const parseWidgetRegistration = (b: Record<string, unknown>, topics: ReadonlySet<string>): WidgetRegistration | string => {
  const token = typeof b.token === "string" ? b.token.toLowerCase() : ""
  if (!APNS_TOKEN.test(token)) return "token must be the WidgetKit push token in hex"
  if (b.environment !== "development" && b.environment !== "production") return "environment must be development or production"
  if (typeof b.topic !== "string" || !topics.has(b.topic)) return "topic is not an app this service pushes to"
  if (typeof b.readKeyHash !== "string" || !SHA256_B64URL.test(b.readKeyHash)) return "readKeyHash must be the base64url SHA-256 of the read key"
  return { token, environment: b.environment === "production" ? "production" : "sandbox", topic: b.topic, readKeyHash: b.readKeyHash }
}

export interface WidgetSnapshot {
  readonly seq: number
  readonly urgent: boolean
  /** Lowercased phone device id to its box and signature. */
  readonly sealed: ReadonlyArray<{ readonly phone: string; readonly box: string; readonly sig: string }>
}

/** The PUT widget-snapshot body, or why it is refused. */
export const parseWidgetSnapshot = (b: Record<string, unknown>): WidgetSnapshot | string => {
  if (typeof b.seq !== "number" || !Number.isSafeInteger(b.seq) || b.seq < 0) return "seq must be a non-negative integer"
  if (b.urgent !== undefined && typeof b.urgent !== "boolean") return "urgent must be true or false"
  const sealed = b.sealed
  if (typeof sealed !== "object" || sealed === null || Array.isArray(sealed)) return "sealed must map phone device ids to {box, sig}"
  const entries = Object.entries(sealed as Record<string, unknown>)
  if (entries.length === 0) return "sealed must name at least one phone"
  if (entries.length > MAX_WIDGET_BOXES) return `at most ${MAX_WIDGET_BOXES} boxes per request`
  const out: Array<{ phone: string; box: string; sig: string }> = []
  for (const [id, v] of entries) {
    const phone = id.toLowerCase()
    if (!UUID.test(phone)) return "sealed keys must be phone device ids"
    if (typeof v !== "object" || v === null) return "each sealed entry must be {box, sig}"
    const { box, sig } = v as { box?: unknown; sig?: unknown }
    if (typeof box !== "string" || !box || box.length > MAX_WIDGET_BOX_CHARS || !BASE64URL.test(box)) return `box must be base64url, at most ${MAX_WIDGET_BOX_CHARS} characters`
    if (typeof sig !== "string" || !SIG.test(sig)) return "sig must be 128 hex digits"
    if (out.some((o) => o.phone === phone)) return "sealed names a phone twice"
    out.push({ phone, box, sig })
  }
  return { seq: b.seq, urgent: b.urgent === true, sealed: out }
}

const fromBase64url = (s: string): Uint8Array | null => {
  if (!BASE64URL.test(s)) return null
  try {
    const b64 = s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4)
    return Uint8Array.from(atob(b64), (c) => c.charCodeAt(0))
  } catch {
    return null
  }
}

/** The read key of `Authorization: Widget <base64url>`, 32 bytes; null when absent or malformed. */
export const widgetReadKey = (req: Request): Uint8Array | null => {
  const m = (req.headers.get("authorization") ?? "").match(/^Widget ([A-Za-z0-9_-]{1,128})$/)
  const key = m ? fromBase64url(m[1]!) : null
  return key && key.length === 32 ? key : null
}

/** Whether SHA-256 of `key` is `readKeyHash`, compared in constant time. */
export const widgetReadKeyMatches = async (key: Uint8Array, readKeyHash: string): Promise<boolean> => {
  const want = fromBase64url(readKeyHash)
  const got = new Uint8Array(await crypto.subtle.digest("SHA-256", key))
  if (!want || want.length !== got.length) return false
  return crypto.subtle.timingSafeEqual(got, want)
}

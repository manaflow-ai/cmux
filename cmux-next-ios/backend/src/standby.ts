/**
 * Starting cmux from a phone (PROTOCOL.md "Starting cmux from a phone", `mac-standby-v1`): the pieces of the
 * standby socket and the wake that need no hub state. The standby key is a P-256 key the Mac's hostd makes; the
 * service keeps only its public point and accepts it for one thing, the Mac's standby socket. The Worker never
 * checks a phone's wake signature (it has no phone keys): the Mac's helper does.
 */

/** The `X-Cmux-Standby` header of a standby socket's upgrade. */
export const STANDBY_HEADER = "x-cmux-standby"
/** How far `issuedAtMs` may be from the hub's clock, either way. */
export const STANDBY_SKEW_MS = 120_000
/** Standby socket opens a minute per Mac before `429 rate_limited`. */
export const STANDBY_OPENS_PER_MINUTE = 10
/** Wakes a minute per user before `429 rate_limited`. */
export const WAKES_PER_MINUTE = 10
/** How long the hub waits for the helper's `wake_result` before answering `sent` (STANDBY_WAKE_WAIT_MS overrides). */
export const WAKE_WAIT_MS = 8_000

/** An uncompressed P-256 point (X9.63), lowercase hex. */
export const STANDBY_PUBLIC_KEY = /^04[0-9a-f]{128}$/
const SIGNATURE = /^[0-9a-f]{128}$/
const NONCE = /^[0-9a-f]{32}$/
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
/** What a helper's `wake_result` may say. */
export const WAKE_RESULTS: ReadonlySet<string> = new Set(["starting", "running", "refused"])
const REASON = /^[a-z_]{1,32}$/

export const hexBytes = (hex: string): Uint8Array<ArrayBuffer> => {
  const out = new Uint8Array(hex.length / 2)
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16)
  return out
}

const hex = (bytes: ArrayBuffer | Uint8Array) => [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, "0")).join("")

/** The bytes the standby key signs to open the socket. `space` is the build space header value ("" for stable). */
export const standbyMessage = (deviceId: string, space: string, issuedAtMs: number) =>
  new TextEncoder().encode(`cmux-mobile standby v1\n${deviceId}\n${space}\n${issuedAtMs}`)

/** The bytes a phone's identity key signs for a wake (checked by the Mac's helper, never here). */
export const wakeMessage = (macId: string, phoneId: string, issuedAtMs: number, nonce: string) =>
  new TextEncoder().encode(`cmux-mobile wake v1\n${macId}\n${phoneId}\n${issuedAtMs}\n${nonce}`)

/** `v1 <issuedAtMs> <signature hex>`, or null for anything else. */
export const parseStandbyHeader = (value: string | null): { issuedAtMs: number; signature: string } | null => {
  const parts = (value ?? "").trim().split(/\s+/)
  if (parts.length !== 3 || parts[0] !== "v1" || !/^[0-9]{1,16}$/.test(parts[1]!) || !SIGNATURE.test(parts[2]!)) return null
  const issuedAtMs = Number(parts[1])
  return Number.isSafeInteger(issuedAtMs) ? { issuedAtMs, signature: parts[2]! } : null
}

/** The public key as WebCrypto takes it; null when it is not a point on P-256. */
export const importStandbyKey = async (publicKey: string): Promise<CryptoKey | null> => {
  if (!STANDBY_PUBLIC_KEY.test(publicKey)) return null
  try {
    return await crypto.subtle.importKey("raw", hexBytes(publicKey), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"])
  } catch {
    return null
  }
}

/** Whether `signature` (raw r || s hex) over the standby message verifies with `publicKey`. */
export const verifyStandby = async (publicKey: string, deviceId: string, space: string, issuedAtMs: number, signature: string): Promise<boolean> => {
  const key = await importStandbyKey(publicKey)
  if (!key || !SIGNATURE.test(signature)) return false
  try {
    return await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, hexBytes(signature), standbyMessage(deviceId, space, issuedAtMs))
  } catch {
    return false
  }
}

/** First 8 bytes of the point's SHA-256, hex: how the key is named in answers and logs. */
export const keyFingerprint = async (publicKey: string) => hex(await crypto.subtle.digest("SHA-256", hexBytes(publicKey))).slice(0, 16)

/** A phone's wake request as the hub forwards it, shape-checked; a string names what is wrong. */
export interface WakeRequest {
  phoneDeviceId: string
  issuedAtMs: number
  nonce: string
  signature: string
}

export const parseWake = (b: Record<string, unknown>): WakeRequest | string => {
  const phoneDeviceId = typeof b.phoneDeviceId === "string" ? b.phoneDeviceId.toLowerCase() : ""
  if (!UUID.test(phoneDeviceId)) return "phoneDeviceId must be your phone's device id"
  if (typeof b.issuedAtMs !== "number" || !Number.isSafeInteger(b.issuedAtMs) || b.issuedAtMs <= 0) return "issuedAtMs must be epoch milliseconds"
  if (typeof b.nonce !== "string" || !NONCE.test(b.nonce)) return "nonce must be 32 lowercase hex digits"
  if (typeof b.signature !== "string" || !SIGNATURE.test(b.signature)) return "signature must be 128 lowercase hex digits"
  return { phoneDeviceId, issuedAtMs: b.issuedAtMs, nonce: b.nonce, signature: b.signature }
}

/** A helper's `wake_result`, kept to the fixed words; null for anything else. */
export const parseWakeResult = (f: Record<string, unknown>): { id: string; result: string; reason?: string } | null => {
  if (typeof f.id !== "string" || !UUID.test(f.id) || typeof f.result !== "string" || !WAKE_RESULTS.has(f.result)) return null
  const reason = typeof f.reason === "string" && REASON.test(f.reason) ? f.reason : undefined
  return { id: f.id, result: f.result, ...(reason ? { reason } : {}) }
}

/** Counts events in a sliding minute; `take` says whether one more fits. */
export class MinuteWindow {
  private readonly seen = new Map<string, Array<number>>()
  constructor(private readonly max: number) {}
  take(key: string, now = Date.now()): boolean {
    const list = (this.seen.get(key) ?? []).filter((t) => now - t < 60_000)
    if (list.length >= this.max) {
      this.seen.set(key, list)
      return false
    }
    list.push(now)
    this.seen.set(key, list)
    if (this.seen.size > 4096) this.seen.clear()
    return true
  }
}

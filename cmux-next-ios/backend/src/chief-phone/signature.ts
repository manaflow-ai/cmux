// Carrier request signatures (PROTOCOL.md "Chief phone"): `X-Twilio-Signature` is
// base64(HMAC-SHA1(key, full URL + each POST param's key and value, sorted by key)). The simulator signs the same
// way with CHIEF_PHONE_SIM_KEY, so both carriers take one code path. A request whose body is not a form (the
// simulator's voicemail upload) signs the URL alone and carries `bodySHA256` (hex) in its query, as the carrier
// does for JSON bodies.

import { sameString } from "./rules.ts"

export const SIGNATURE_HEADER = "x-twilio-signature"

const b64 = (bytes: Uint8Array) => {
  let s = ""
  for (const b of bytes) s += String.fromCharCode(b)
  return btoa(s)
}

/** The string that is signed: the URL, then each param's key and value in key order. */
export const signedString = (url: string, params: Iterable<[string, string]> = []): string => {
  const pairs = [...params].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
  return url + pairs.map(([k, v]) => k + v).join("")
}

export const sign = async (key: string, url: string, params: Iterable<[string, string]> = []): Promise<string> => {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-1" }, false, ["sign"])
  return b64(new Uint8Array(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(signedString(url, params)))))
}

export const sha256Hex = async (body: ArrayBuffer | Uint8Array): Promise<string> =>
  [...new Uint8Array(await crypto.subtle.digest("SHA-256", body))].map((b) => b.toString(16).padStart(2, "0")).join("")

/** Whether `signature` is the key's signature of this URL and params (constant-time compare). */
export const verify = async (key: string, url: string, params: Iterable<[string, string]>, signature: string | null): Promise<boolean> => {
  if (!signature || signature.length > 128) return false
  return sameString(await sign(key, url, params), signature)
}

export interface SignedRequest {
  /** The form params (a form body), or the query's for a raw body. */
  readonly params: Map<string, string>
  /** The raw body when it was not a form (checked against `bodySHA256`). */
  readonly body: ArrayBuffer | null
}

/**
 * Reads and checks a carrier request. `url` is the URL the carrier signed (the public one). Answers null for a
 * missing or bad signature, or a raw body whose hash is not the signed one: the caller answers 403 with no body.
 */
export const readSigned = async (req: Request, url: string, key: string, maxBytes: number): Promise<SignedRequest | null> => {
  const signature = req.headers.get(SIGNATURE_HEADER)
  if (!signature) return null
  const type = (req.headers.get("content-type") ?? "").toLowerCase()
  const declared = Number(req.headers.get("content-length"))
  if (Number.isFinite(declared) && declared > maxBytes) return null
  const raw = await req.arrayBuffer()
  if (raw.byteLength > maxBytes) return null
  const query = new URL(url).searchParams
  if (type.startsWith("application/x-www-form-urlencoded")) {
    const form = new URLSearchParams(new TextDecoder().decode(raw))
    const params = new Map<string, string>()
    // A repeated key keeps its last value; the signature covers every pair as sent.
    const pairs: Array<[string, string]> = [...form.entries()]
    for (const [k, v] of pairs) params.set(k, v)
    if (!(await verify(key, url, pairs, signature))) return null
    for (const [k, v] of query) if (!params.has(k)) params.set(k, v)
    return { params, body: null }
  }
  if (!(await verify(key, url, [], signature))) return null
  const hash = query.get("bodySHA256")
  if (raw.byteLength > 0 && (!hash || !sameString(await sha256Hex(raw), hash.toLowerCase()))) return null
  return { params: new Map(query), body: raw.byteLength ? raw : null }
}

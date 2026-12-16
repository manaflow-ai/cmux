// Call room tokens (PROTOCOL.md "Chief phone", "The call room"): HMAC-SHA256 with CHIEF_PHONE_ROOM_KEY.
// - The carrier's media token: `<expiresAtMs>.<sig>` over `media|<callId>|<expiresAtMs>`; 60 s, single use (the room
//   takes one carrier join).
// - The Mac's ticket: `<deviceId>.<expiresAtMs>.<sig>` over `mac|<callId>|<deviceId>|<expiresAtMs>`; 60 s, bound to the
//   Mac the call was rung to (the room checks it is the one it expects, once).

import type { ChiefPhoneEnv } from "./carrier.ts"
import { MAC_TICKET_TTL_MS, MEDIA_TOKEN_TTL_MS, sameString } from "./rules.ts"

/** Only these environments may run on the built-in key when CHIEF_PHONE_ROOM_KEY is unset. */
const DEV_KEY_ENVIRONMENTS: ReadonlySet<string> = new Set(["test", "local", "dev"])
const DEV_ROOM_KEY = "chief-phone-dev-room-key-not-secret"

/** The room key, or null when none is set outside dev and test (the routes then say calls aren't set up). */
export const roomKey = (env: Pick<ChiefPhoneEnv, "CHIEF_PHONE_ROOM_KEY" | "ENVIRONMENT">): string | null =>
  env.CHIEF_PHONE_ROOM_KEY || (DEV_KEY_ENVIRONMENTS.has(env.ENVIRONMENT) ? DEV_ROOM_KEY : null)

const b64url = (bytes: Uint8Array) => {
  let s = ""
  for (const b of bytes) s += String.fromCharCode(b)
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
}

const mac = async (key: string, text: string) => {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"])
  return b64url(new Uint8Array(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(text))))
}

export const mediaToken = async (key: string, callId: string, now: number): Promise<string> => {
  const exp = now + MEDIA_TOKEN_TTL_MS
  return `${exp}.${await mac(key, `media|${callId}|${exp}`)}`
}

export const checkMediaToken = async (key: string, callId: string, token: string, now: number): Promise<boolean> => {
  const m = /^(\d{13})\.([A-Za-z0-9_-]{43})$/.exec(token)
  if (!m) return false
  const exp = Number(m[1])
  if (!(exp > now) || exp > now + MEDIA_TOKEN_TTL_MS) return false
  return sameString(await mac(key, `media|${callId}|${exp}`), m[2]!)
}

export const macTicket = async (key: string, callId: string, deviceId: string, now: number): Promise<string> => {
  const exp = now + MAC_TICKET_TTL_MS
  return `${deviceId}.${exp}.${await mac(key, `mac|${callId}|${deviceId}|${exp}`)}`
}

/** The ticket's Mac device id when the ticket is good for this call now, else null. */
export const checkMacTicket = async (key: string, callId: string, ticket: string, now: number): Promise<string | null> => {
  const m = /^([0-9a-f-]{36})\.(\d{13})\.([A-Za-z0-9_-]{43})$/.exec(ticket)
  if (!m) return null
  const exp = Number(m[2])
  if (!(exp > now) || exp > now + MAC_TICKET_TTL_MS) return null
  return sameString(await mac(key, `mac|${callId}|${m[1]}|${exp}`), m[3]!) ? m[1]! : null
}

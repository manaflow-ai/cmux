import { env } from "cloudflare:workers"
import { expect } from "vitest"
import { sha256Hex, sign } from "../src/chief-phone/signature.ts"
import { call, connect, sockOf, token, worker, type Sock } from "./helpers.ts"

/** The local simulator key (wrangler.jsonc top level, the config the tests run on). */
export const SIM_KEY = (env as unknown as { CHIEF_PHONE_SIM_KEY: string }).CHIEF_PHONE_SIM_KEY
export const BASE = "https://api.test"
export const OWNER_PHONE = "+14155550123"

/** A user of their own (personal space), with a Chief number and a verified owner phone when asked. */
export const newUser = async () => {
  const sub = `cp-${crypto.randomUUID().slice(0, 8)}`
  return { sub, tok: await token(sub), team: `personal-${sub}` }
}

export const provision = async (tok: string) => {
  const r = await call("POST", "/v1/me/chief-phone/number", tok, {})
  expect(r.status, JSON.stringify(r.json)).toBe(200)
  return r.json.number as string
}

/** A signed carrier webhook (form body), as the carrier sends it. */
export const hook = async (kind: string, params: Record<string, string>, opts: { key?: string; signature?: string | null } = {}) => {
  const url = `${BASE}/v1/chief-phone/hooks/${kind}`
  const pairs = Object.entries(params)
  const signature = opts.signature === undefined ? await sign(opts.key ?? SIM_KEY, url, pairs) : opts.signature
  const res = await worker.fetch(url, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", ...(signature ? { "x-twilio-signature": signature } : {}) },
    body: new URLSearchParams(params).toString()
  })
  return { status: res.status, text: await res.text() }
}

/** The simulator's voicemail upload: the WAV as the body, params in the query with its hash, the URL signed. */
export const voicemail = async (params: Record<string, string>, wav: Uint8Array) => {
  const q = new URLSearchParams({ ...params, bodySHA256: await sha256Hex(wav) })
  const url = `${BASE}/v1/chief-phone/hooks/voicemail?${q}`
  const res = await worker.fetch(url, { method: "POST", headers: { "content-type": "audio/wav", "x-twilio-signature": await sign(SIM_KEY, url) }, body: wav })
  return { status: res.status, text: await res.text() }
}

/** An 8 kHz mono 16-bit WAV of `ms` of a tone. */
export const wavOf = (ms: number): Uint8Array => {
  const samples = Math.round((8000 * ms) / 1000)
  const out = new Uint8Array(44 + samples * 2)
  const v = new DataView(out.buffer)
  const ascii = (at: number, s: string) => [...s].forEach((c, i) => v.setUint8(at + i, c.charCodeAt(0)))
  ascii(0, "RIFF")
  v.setUint32(4, 36 + samples * 2, true)
  ascii(8, "WAVE")
  ascii(12, "fmt ")
  v.setUint32(16, 16, true)
  v.setUint16(20, 1, true)
  v.setUint16(22, 1, true)
  v.setUint32(24, 8000, true)
  v.setUint32(28, 16000, true)
  v.setUint16(32, 2, true)
  v.setUint16(34, 16, true)
  ascii(36, "data")
  v.setUint32(40, samples * 2, true)
  for (let i = 0; i < samples; i++) v.setInt16(44 + i * 2, Math.round(8000 * Math.sin(i / 4)), true)
  return out
}

/** Gets a number and verifies OWNER_PHONE as its owner by calling it and typing the code. */
export const verifiedUser = async () => {
  const u = await newUser()
  const number = await provision(u.tok)
  const started = await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })
  expect(started.status).toBe(200)
  const gather = await hook("voice", { To: number, From: OWNER_PHONE, CallSid: `CA${crypto.randomUUID()}` })
  expect(gather.text).toContain("<Gather")
  const done = await hook("verify", { To: number, From: OWNER_PHONE, CallSid: "CAv", Digits: started.json.verify.code })
  expect(done.text).toContain("Your phone is verified. You can call Chief now.")
  return { ...u, number }
}

/** A Mac of the user that takes calls (registered with `chief-phone-v1`), its signaling socket open. */
export const callMacOf = async (u: { tok: string; team: string }, capabilities: Array<string> = ["chief-phone-v1"]): Promise<{ deviceId: string; sock: Sock }> => {
  const deviceId = crypto.randomUUID()
  const r = await call("POST", "/v1/devices", u.tok, { deviceId, kind: "mac", name: "Studio", teamId: u.team, capabilities })
  expect(r.status, JSON.stringify(r.json)).toBe(200)
  return { deviceId, sock: await connect(u.tok, u.team, deviceId) }
}

/** Opens a WebSocket on the Worker (an https URL for workerd's fetch). */
export const openSocket = async (url: string): Promise<{ status: number; sock?: Sock }> => {
  const res = await worker.fetch(url.replace(/^wss:/, "https:").replace(/^ws:/, "http:"), { headers: { Upgrade: "websocket" } })
  return res.status === 101 ? { status: 101, sock: sockOf(res.webSocket!) } : { status: res.status }
}

export const streamUrlOf = (twiml: string) => /<Stream url="([^"]+)"/.exec(twiml)?.[1]?.replace(/&amp;/g, "&") ?? ""

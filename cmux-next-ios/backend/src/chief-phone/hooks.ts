// The carrier's side of Chief phone (PROTOCOL.md "Chief phone"): the voice webhooks (no bearer; each checks the
// carrier signature before anything else, and a bad one is a bare 403) and the two call room sockets.

import type { Env } from "../env.ts"
import { carrierFor } from "./carrier.ts"
import { chiefHub, lineOf, publicOrigin, publicUrl } from "./http.ts"
import { CALL_ID, LINES, normalizeNumber, VOICEMAIL_MAX_BYTES } from "./rules.ts"
import { readSigned } from "./signature.ts"
import { checkMacTicket, checkMediaToken, roomKey } from "./tokens.ts"
import { connectStream, gatherCode, hangup, record, reject, sayHangup, twimlResponse } from "./twiml.ts"

const FORM_MAX_BYTES = 64 * 1024
const HOOK = /^\/v1\/chief-phone\/hooks\/(voice|verify|after|voicemail)$/
const MEDIA = /^\/v1\/chief-phone\/calls\/([0-9a-f]{32})\/media(?:\/([^/]+))?$/
const MAC = /^\/v1\/chief-phone\/calls\/([0-9a-f]{32})\/mac$/

const forbidden = () => new Response(null, { status: 403 })

/** A RIFF/WAVE file, by its header. */
export const isWav = (b: Uint8Array) =>
  b.byteLength > 44 && String.fromCharCode(...b.subarray(0, 4)) === "RIFF" && String.fromCharCode(...b.subarray(8, 12)) === "WAVE"

/** Answers a `/v1/chief-phone/*` request, or null for another path. */
export const chiefPhoneHooks = async (req: Request, env: Env, path: string): Promise<Response | null> => {
  if (!path.startsWith("/v1/chief-phone/")) return null
  const hook = HOOK.exec(path)
  if (hook) return req.method === "POST" ? webhook(req, env, hook[1] as "voice" | "verify" | "after" | "voicemail") : new Response(null, { status: 405 })
  const media = MEDIA.exec(path)
  if (media) return roomSocket(req, env, media[1]!, "carrier", media[2] ?? new URL(req.url).searchParams.get("t") ?? "")
  const mac = MAC.exec(path)
  if (mac) return roomSocket(req, env, mac[1]!, "mac", new URL(req.url).searchParams.get("ticket") ?? "")
  return new Response(null, { status: 404 })
}

const webhook = async (req: Request, env: Env, kind: "voice" | "verify" | "after" | "voicemail"): Promise<Response> => {
  const carrier = carrierFor(env)
  if (!carrier) return forbidden()
  const signed = await readSigned(req, publicUrl(req, env), carrier.signingKey, kind === "voicemail" ? VOICEMAIL_MAX_BYTES : FORM_MAX_BYTES)
  if (!signed) return forbidden()
  const p = signed.params
  const now = Date.now()
  const origin = publicOrigin(req, env)
  const to = normalizeNumber(p.get("To"))
  const from = normalizeNumber(p.get("From"))
  const callSid = (p.get("CallSid") ?? "").slice(0, 64)
  const owner = to ? await lineOf(env, to).owner() : null
  if (!owner || !callSid) return twimlResponse(sayHangup(LINES.notTaking))
  const hub = chiefHub(env, owner)
  const voicemailAt = `${origin}/v1/chief-phone/hooks/voicemail`

  if (kind === "voice") {
    const a = await hub.inbound({ from, callSid, origin, now })
    switch (a.decision) {
      case "verify":
        return twimlResponse(gatherCode(`${origin}/v1/chief-phone/hooks/verify`))
      case "refuse":
        return twimlResponse(sayHangup(LINES.ownerOnly))
      case "reject":
        return twimlResponse(reject())
      case "voicemail":
        return twimlResponse(record(voicemailAt))
      case "busy":
        return twimlResponse(record(voicemailAt, LINES.busy))
      case "connect":
        return twimlResponse(connectStream(`${origin}/v1/chief-phone/hooks/after`, a.streamUrl))
      default:
        return twimlResponse(sayHangup(LINES.notTaking))
    }
  }

  if (kind === "verify") {
    if (!from) return twimlResponse(sayHangup(LINES.notTaking))
    const r = await hub.verify(from, (p.get("Digits") ?? "").slice(0, 16), now)
    if (r === "verified") return twimlResponse(sayHangup(LINES.verified))
    if (r === "retry") return twimlResponse(gatherCode(`${origin}/v1/chief-phone/hooks/verify`, LINES.verifyWrong))
    if (r === "give_up") return twimlResponse(sayHangup(LINES.verifyGiveUp))
    return twimlResponse(sayHangup(LINES.notTaking))
  }

  if (kind === "after") {
    const call = await hub.callOf(callSid)
    if (!call) return twimlResponse(hangup())
    const ns = env.CHIEF_CALL_ROOM
    const outcome = await ns.get(ns.idFromName(call.id)).finish()
    // The Mac never joined, or left before it said anything: the caller can still leave a message.
    return twimlResponse(outcome.answered ? hangup() : record(voicemailAt))
  }

  // voicemail
  const audio = await carrier.recording(p, signed.body)
  const secs = Number(p.get("RecordingDuration") ?? "0")
  if (audio && isWav(audio) && audio.byteLength <= VOICEMAIL_MAX_BYTES)
    await hub.voicemailPut({ callSid, from, audio, seconds: Number.isFinite(secs) ? secs : 0, now })
  return twimlResponse(sayHangup(LINES.gotIt))
}

const roomSocket = async (req: Request, env: Env, callId: string, side: "carrier" | "mac", credential: string): Promise<Response> => {
  if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response(null, { status: 426 })
  const key = roomKey(env)
  if (!key || !CALL_ID.test(callId) || credential.length > 256) return forbidden()
  const now = Date.now()
  const headers = new Headers({ upgrade: "websocket" })
  if (side === "carrier") {
    if (!(await checkMediaToken(key, callId, credential, now))) return forbidden()
  } else {
    const mac = await checkMacTicket(key, callId, credential, now)
    if (!mac) return forbidden()
    headers.set("x-chief-mac", mac)
  }
  const ns = env.CHIEF_CALL_ROOM
  return ns.get(ns.idFromName(callId)).fetch(`https://chief-call-room/${side}`, { headers })
}

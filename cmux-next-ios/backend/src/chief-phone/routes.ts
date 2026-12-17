// The app's Chief phone routes (PROTOCOL.md "Chief phone", `/v1/me/chief-phone*`, Stack bearer). The caller's
// owner key and build space name their hub; the number's line object maps the number back to them.

import type { Env } from "../env.ts"
import { carrierFor, CarrierError } from "./carrier.ts"
import { chiefHub, fail, json, lineOf, publicOrigin } from "./http.ts"
import type { LineOwner } from "./line.ts"
import { AREA_CODE, normalizeNumber } from "./rules.ts"
import { roomKey } from "./tokens.ts"

/** Tries past a number another user holds (the simulator's pick is deterministic). */
const PROVISION_ATTEMPTS = 8

const readBody = async (req: Request): Promise<Record<string, unknown> | null> => {
  try {
    const v = await req.json()
    return typeof v === "object" && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
  } catch {
    return null
  }
}

const VOICEMAIL_PATH = /^\/v1\/me\/chief-phone\/voicemails\/([0-9a-f]{32})(\/audio)?$/

/** Answers a `/v1/me/chief-phone*` request, or null for another path. */
export const chiefPhoneRoutes = async (req: Request, env: Env, path: string, owner: LineOwner): Promise<Response | null> => {
  if (path !== "/v1/me/chief-phone" && !path.startsWith("/v1/me/chief-phone/")) return null
  const method = req.method
  const now = Date.now()
  const carrier = carrierFor(env)
  const configured = !!carrier && !!roomKey(env)
  const hub = () => chiefHub(env, owner)
  const view = async () => ({ configured, provider: configured ? carrier!.name : null, ...(await hub().view(Date.now())) })
  const notConfigured = () => fail(503, "chief_phone.not_configured", "calls to Chief aren't set up on this server")

  if (path === "/v1/me/chief-phone") {
    if (method === "GET") return json(await view())
    if (method === "PUT") {
      const b = await readBody(req)
      if (!b || typeof b.enabled !== "boolean") return fail(400, "bad_request", "enabled must be a boolean")
      if (!configured) return notConfigured()
      if ((await hub().setEnabled(b.enabled)) === "no_number") return fail(409, "chief_phone.no_number", "get a number first")
      return json(await view())
    }
    return fail(405, "method_not_allowed", "method not allowed")
  }

  if (path === "/v1/me/chief-phone/number") {
    if (method === "POST") {
      const b = (await readBody(req)) ?? {}
      const area = b.area_code
      if (area !== undefined && area !== null && (typeof area !== "string" || !AREA_CODE.test(area))) return fail(400, "bad_request", "area_code must be three digits")
      if (!configured) return notConfigured()
      const begun = await hub().provisionBegin(now)
      if (begun === "has_number") return fail(409, "chief_phone.has_number", "this account already has a number")
      if (begun === "rate_limited") return fail(429, "rate_limited", "too many numbers today; try again tomorrow")
      try {
        const voiceUrl = `${publicOrigin(req, env)}/v1/chief-phone/hooks/voice`
        for (let attempt = 0; attempt < PROVISION_ATTEMPTS; attempt++) {
          const got = await carrier!.provision({ ...(typeof area === "string" ? { areaCode: area } : {}), seed: `${owner.space}|${owner.ownerKey}`, attempt, voiceUrl })
          if (await lineOf(env, got.number).claim(owner)) {
            await hub().provisionDone(got.number, got.ref)
            return json(await view())
          }
          // Another user holds it: a live carrier's new number goes back at once.
          if (carrier!.name !== "sim") await carrier!.release(got.ref)
        }
        throw new CarrierError("no free number")
      } catch (e) {
        await hub().provisionFailed()
        console.log(JSON.stringify({ msg: "chief phone provision failed", error: String(e).slice(0, 200) }))
        return fail(502, "chief_phone.carrier_failed", "couldn't get a number; try again")
      }
    }
    if (method === "DELETE") {
      const released = await hub().release()
      if (released.number) await lineOf(env, released.number).release(owner)
      if (released.ref && carrier)
        await carrier.release(released.ref).catch((e: unknown) => console.log(JSON.stringify({ msg: "chief phone release failed", error: String(e).slice(0, 200) })))
      return json(await view())
    }
    return fail(405, "method_not_allowed", "method not allowed")
  }

  if (path === "/v1/me/chief-phone/owner") {
    if (method === "POST") {
      const b = await readBody(req)
      const number = normalizeNumber(b?.number)
      if (!number) return fail(400, "bad_request", "number must be a phone number in international format, like +14155550123")
      if (!configured) return notConfigured()
      const r = await hub().ownerStart(number, now)
      if (r === "no_number") return fail(409, "chief_phone.no_number", "get a number first")
      if (r === "rate_limited") return fail(429, "rate_limited", "too many codes this hour; try again later")
      return json({ verify: { code: r.code, expires_at: new Date(r.expiresAt).toISOString() } })
    }
    if (method === "DELETE") {
      await hub().ownerClear()
      return json(await view())
    }
    return fail(405, "method_not_allowed", "method not allowed")
  }

  if (path === "/v1/me/chief-phone/voicemails") {
    if (method !== "GET") return fail(405, "method_not_allowed", "method not allowed")
    return json(await hub().voicemails(now))
  }

  const vm = VOICEMAIL_PATH.exec(path)
  if (vm) {
    const id = vm[1]!
    if (vm[2]) {
      if (method !== "GET") return fail(405, "method_not_allowed", "method not allowed")
      const audio = await hub().voicemailAudio(id)
      if (!audio) return fail(404, "not_found", "no such voicemail")
      return new Response(audio, { headers: { "content-type": "audio/wav", "cache-control": "no-store", "content-length": String(audio.byteLength) } })
    }
    if (method !== "DELETE") return fail(405, "method_not_allowed", "method not allowed")
    return (await hub().voicemailDelete(id)) ? json({ deleted: true, id }) : fail(404, "not_found", "no such voicemail")
  }

  return fail(404, "not_found", "no such route")
}

/** Account deletion (`DELETE /v1/me`): the number goes back to the carrier and its line is freed. */
export const releaseChiefPhone = async (env: Env, owner: LineOwner): Promise<void> => {
  const released = await chiefHub(env, owner).release()
  if (released.number) await lineOf(env, released.number).release(owner)
  const carrier = carrierFor(env)
  if (released.ref && carrier) await carrier.release(released.ref)
}

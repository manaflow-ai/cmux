// The carrier behind Chief phone numbers (PROTOCOL.md "Chief phone"). Two adapters:
// - `sim`: a fake phone network (scripts/chief-phone-sim). Numbers are fictional (+1555010xxxx), picked
//   deterministically; webhooks are signed with CHIEF_PHONE_SIM_KEY; a voicemail is the webhook's own body.
// - `twilio`: numbers through the IncomingPhoneNumbers REST API with TWILIO_ACCOUNT_SID / TWILIO_AUTH_TOKEN, webhooks
//   signed with the auth token, a voicemail fetched from the recording URL. Only made when CHIEF_PHONE_PROVIDER is
//   `twilio` and both secrets are set.
// With CHIEF_PHONE_PROVIDER unset (or a carrier missing its secret) there is no carrier: `configured:false`.

export interface ChiefPhoneEnv {
  readonly ENVIRONMENT: string
  /** `sim` or `twilio`; unset: calls aren't set up. */
  readonly CHIEF_PHONE_PROVIDER?: string
  readonly CHIEF_PHONE_SIM_KEY?: string
  readonly TWILIO_ACCOUNT_SID?: string
  readonly TWILIO_AUTH_TOKEN?: string
  /** Signs call room tokens (src/chief-phone/tokens.ts); a built-in key stands in on dev and test only. */
  readonly CHIEF_PHONE_ROOM_KEY?: string
  /** The origin the carrier reaches this Worker at, when a proxy in front changes it (else the request's own). */
  readonly CHIEF_PHONE_PUBLIC_ORIGIN?: string
}

export interface Provisioned {
  /** E.164. */
  readonly number: string
  /** The carrier's id for the number (released with it). */
  readonly ref: string
}

export interface Carrier {
  readonly name: "sim" | "twilio"
  /** The key webhooks are signed with. */
  readonly signingKey: string
  /** A new number whose voice webhook is `voiceUrl`. `attempt` moves a deterministic pick past a taken number. */
  provision(o: { readonly areaCode?: string; readonly seed: string; readonly attempt: number; readonly voiceUrl: string }): Promise<Provisioned>
  release(ref: string): Promise<void>
  /** The recording of a voicemail webhook as WAV bytes, or null when there is none. */
  recording(params: ReadonlyMap<string, string>, body: ArrayBuffer | null): Promise<Uint8Array | null>
}

export class CarrierError extends Error {}

type Fetch = (req: Request) => Promise<Response>

export const simCarrier = (key: string): Carrier => ({
  name: "sim",
  signingKey: key,
  async provision({ seed, attempt }) {
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${key}|${seed}|${attempt}`)))
    const n = (((digest[0]! << 8) | digest[1]!) * 256 + digest[2]!) % 10_000
    const number = `+1555010${n.toString().padStart(4, "0")}`
    return { number, ref: `sim:${number}` }
  },
  async release() {},
  async recording(_params, body) {
    return body && body.byteLength ? new Uint8Array(body) : null
  }
})

const TWILIO_API = "https://api.twilio.com/2010-04-01"
const TWILIO_SID = /^AC[0-9a-f]{32}$/
const NUMBER_SID = /^PN[0-9a-f]{32}$/

export const twilioCarrier = (accountSid: string, authToken: string, send: Fetch = (r) => fetch(r)): Carrier => {
  const auth = `Basic ${btoa(`${accountSid}:${authToken}`)}`
  const base = `${TWILIO_API}/Accounts/${encodeURIComponent(accountSid)}`
  const call = async (method: string, path: string, form?: Record<string, string>) => {
    const res = await send(
      new Request(`${base}${path}`, {
        method,
        headers: { authorization: auth, ...(form ? { "content-type": "application/x-www-form-urlencoded" } : {}) },
        ...(form ? { body: new URLSearchParams(form).toString() } : {})
      })
    )
    if (!res.ok && res.status !== 404) throw new CarrierError(`carrier ${method} ${path.split("?")[0]} answered ${res.status}`)
    return res
  }
  return {
    name: "twilio",
    signingKey: authToken,
    async provision({ areaCode, voiceUrl }) {
      const q = new URLSearchParams({ VoiceEnabled: "true", PageSize: "1", ...(areaCode ? { AreaCode: areaCode } : {}) })
      const found = (await (await call("GET", `/AvailablePhoneNumbers/US/Local.json?${q}`)).json()) as { available_phone_numbers?: Array<{ phone_number?: string }> }
      const pick = found.available_phone_numbers?.[0]?.phone_number
      if (!pick) throw new CarrierError("no number available")
      const bought = (await (await call("POST", "/IncomingPhoneNumbers.json", { PhoneNumber: pick, VoiceUrl: voiceUrl, VoiceMethod: "POST" })).json()) as { sid?: string; phone_number?: string }
      if (!bought.sid || !NUMBER_SID.test(bought.sid) || !bought.phone_number) throw new CarrierError("carrier answered without a number")
      return { number: bought.phone_number, ref: bought.sid }
    },
    async release(ref) {
      if (!NUMBER_SID.test(ref)) return
      await call("DELETE", `/IncomingPhoneNumbers/${ref}.json`)
    },
    async recording(params) {
      const url = params.get("RecordingUrl")
      // Only this account's own recordings, so the credentials never go to another host.
      if (!url || !url.startsWith(`${base}/Recordings/`) || !/^[A-Za-z0-9/._:-]+$/.test(url)) return null
      const res = await send(new Request(`${url}.wav`, { headers: { authorization: auth } }))
      if (!res.ok) return null
      return new Uint8Array(await res.arrayBuffer())
    }
  }
}

/** The configured carrier, or null (`configured:false`). `send` replaces fetch for the live carrier (tests). */
export const carrierFor = (env: ChiefPhoneEnv, send?: Fetch): Carrier | null => {
  switch (env.CHIEF_PHONE_PROVIDER) {
    case "sim":
      return env.CHIEF_PHONE_SIM_KEY ? simCarrier(env.CHIEF_PHONE_SIM_KEY) : null
    case "twilio":
      return env.TWILIO_ACCOUNT_SID && TWILIO_SID.test(env.TWILIO_ACCOUNT_SID) && env.TWILIO_AUTH_TOKEN ? twilioCarrier(env.TWILIO_ACCOUNT_SID, env.TWILIO_AUTH_TOKEN, send) : null
    default:
      return null
  }
}

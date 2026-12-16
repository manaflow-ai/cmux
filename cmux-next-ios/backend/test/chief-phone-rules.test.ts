import { describe, expect, it } from "vitest"
import { carrierFor, simCarrier, twilioCarrier } from "../src/chief-phone/carrier.ts"
import { callMac, macState } from "../src/chief-phone/hub-ops.ts"
import { decideInbound, maskNumber, normalizeNumber, REFUSED_LINES_PER_DAY, sameString, type InboundFacts } from "../src/chief-phone/rules.ts"
import { sign, signedString, verify } from "../src/chief-phone/signature.ts"
import { checkMacTicket, checkMediaToken, macTicket, mediaToken, roomKey } from "../src/chief-phone/tokens.ts"
import { connectStream, gatherCode, record, reject, sayHangup, xml } from "../src/chief-phone/twiml.ts"

// Chief phone's pure pieces (PROTOCOL.md "Chief phone"): the rules, TwiML, the carrier signature, room tokens and
// the carrier adapters (the live one only against a fake fetch).

describe("numbers", () => {
  it("normalizes E.164 and refuses the rest", () => {
    expect(normalizeNumber("+1 (415) 555-0123")).toBe("+14155550123")
    expect(normalizeNumber("4155550123")).toBeNull()
    expect(normalizeNumber("+0123456789")).toBeNull()
    expect(normalizeNumber(42)).toBeNull()
  })
  it("masks all but the country code and the last four digits", () => {
    expect(maskNumber("+14155550123")).toBe("+14••• ••0123")
    expect(maskNumber("+14155550123")).not.toContain("555")
  })
  it("compares in constant shape", () => {
    expect(sameString("123456", "123456")).toBe(true)
    expect(sameString("123456", "123457")).toBe(false)
    expect(sameString("12345", "123456")).toBe(false)
    expect(sameString("", "")).toBe(true)
  })
})

describe("the inbound decision (design section 3.2, in order)", () => {
  const base: InboundFacts = { state: "active", owner: "+14155550123", pending: null, from: "+14155550123", refusedToday: 0, busy: false, macOnline: true }
  it("follows steps 1 to 5", () => {
    expect(decideInbound(base)).toBe("connect")
    expect(decideInbound({ ...base, macOnline: false })).toBe("voicemail")
    expect(decideInbound({ ...base, busy: true })).toBe("busy")
    expect(decideInbound({ ...base, state: "paused" })).toBe("not_taking")
    expect(decideInbound({ ...base, state: "off" })).toBe("not_taking")
    expect(decideInbound({ ...base, owner: null })).toBe("not_taking")
    expect(decideInbound({ ...base, from: "+15005550006" })).toBe("refuse")
    expect(decideInbound({ ...base, from: null })).toBe("refuse")
    expect(decideInbound({ ...base, from: "+15005550006", refusedToday: REFUSED_LINES_PER_DAY })).toBe("reject")
  })
  it("gathers the code only from the number being verified, while its code works", () => {
    const pending = { number: "+15005550006", live: true }
    expect(decideInbound({ ...base, owner: null, pending, from: "+15005550006" })).toBe("verify")
    expect(decideInbound({ ...base, owner: null, pending, from: "+14155550123" })).toBe("not_taking")
    expect(decideInbound({ ...base, owner: null, pending: { ...pending, live: false }, from: "+15005550006" })).toBe("not_taking")
    expect(decideInbound({ ...base, state: "paused", owner: null, pending, from: "+15005550006" })).toBe("not_taking")
  })
})

describe("the Mac that takes calls", () => {
  it("is a capable Mac with an open socket, the newest", () => {
    const macs = [
      { deviceId: "a", online: true, capable: false, connectedAt: 9 },
      { deviceId: "b", online: true, capable: true, connectedAt: 1 },
      { deviceId: "c", online: true, capable: true, connectedAt: 5 },
      { deviceId: "d", online: false, capable: true }
    ]
    expect(callMac(macs)?.deviceId).toBe("c")
    expect(macState(macs)).toEqual({ online: true, reason: null })
    expect(macState([])).toEqual({ online: false, reason: "no_mac" })
    expect(macState([{ deviceId: "a", online: true, capable: false }])).toEqual({ online: false, reason: "not_supported" })
    expect(macState([{ deviceId: "a", online: false, capable: true, offlineReason: "quit" }])).toEqual({ online: false, reason: "quit" })
    expect(macState([{ deviceId: "a", online: true, capable: true, offlineReason: "sleep" }])).toEqual({ online: false, reason: "sleep" })
  })
})

describe("TwiML", () => {
  it("escapes every text and attribute", () => {
    expect(xml(`<a href="x">&'</a>`)).toBe("&lt;a href=&quot;x&quot;&gt;&amp;&apos;&lt;/a&gt;")
    const doc = connectStream("https://h/after?a=1&b=2", "wss://h/media/x\"y")
    expect(doc).toContain(`action="https://h/after?a=1&amp;b=2"`)
    expect(doc).toContain(`url="wss://h/media/x&quot;y"`)
    expect(doc.startsWith(`<?xml version="1.0" encoding="UTF-8"?><Response>`)).toBe(true)
  })
  it("builds each answer", () => {
    expect(sayHangup("Hi & bye")).toBe(`<?xml version="1.0" encoding="UTF-8"?><Response><Say>Hi &amp; bye</Say><Hangup/></Response>`)
    expect(reject()).toContain("<Reject/>")
    expect(gatherCode("https://h/verify")).toContain(`<Gather numDigits="6" timeout="10" action="https://h/verify" method="POST">`)
    const rec = record("https://h/voicemail")
    expect(rec).toContain(`<Record maxLength="120" playBeep="true" action="https://h/voicemail" method="POST"/>`)
    expect(rec).toContain("<Say>Your Mac isn&apos;t available right now, so Chief can&apos;t pick up. Leave a message after the tone and Chief will get it when your Mac is back.</Say>")
  })
})

describe("carrier signature", () => {
  // The carrier's own documented example: auth token 12345, this URL and these params.
  const url = "https://mycompany.com/myapp.php?foo=1&bar=2"
  const params: Array<[string, string]> = [
    ["To", "+18005551212"],
    ["Digits", "1234"],
    ["From", "+12349013030"],
    ["CallSid", "CA1234567890ABCDE"],
    ["Caller", "+12349013030"]
  ]
  it("matches the known vector", async () => {
    expect(signedString(url, params)).toBe(`${url}CallSidCA1234567890ABCDECaller+12349013030Digits1234From+12349013030To+18005551212`)
    expect(await sign("12345", url, params)).toBe("0/KCTR6DLpKmkAf8muzZqo1nDgQ=")
    expect(await verify("12345", url, params, "0/KCTR6DLpKmkAf8muzZqo1nDgQ=")).toBe(true)
  })
  it("refuses a tampered param, URL, key or signature", async () => {
    const good = "0/KCTR6DLpKmkAf8muzZqo1nDgQ="
    expect(await verify("12345", url, params.map(([k, v]) => [k, k === "Digits" ? "1235" : v] as [string, string]), good)).toBe(false)
    expect(await verify("12345", url.replace("foo=1", "foo=2"), params, good)).toBe(false)
    expect(await verify("54321", url, params, good)).toBe(false)
    expect(await verify("12345", url, params, good.replace("0", "1"))).toBe(false)
    expect(await verify("12345", url, params, null)).toBe(false)
  })
})

describe("room tokens", () => {
  const key = "k"
  const call = "0123456789abcdef0123456789abcdef"
  const mac = "11111111-2222-4333-8444-555555555555"
  it("a media token is good for its call for 60 s", async () => {
    const t = await mediaToken(key, call, 1_700_000_000_000)
    expect(await checkMediaToken(key, call, t, 1_700_000_000_000 + 59_000)).toBe(true)
    expect(await checkMediaToken(key, call, t, 1_700_000_000_000 + 60_000)).toBe(false)
    expect(await checkMediaToken(key, call.replace("0", "f"), t, 1_700_000_000_000)).toBe(false)
    expect(await checkMediaToken("other", call, t, 1_700_000_000_000)).toBe(false)
  })
  it("a Mac ticket names its Mac and call", async () => {
    const t = await macTicket(key, call, mac, 1_700_000_000_000)
    expect(await checkMacTicket(key, call, t, 1_700_000_000_000)).toBe(mac)
    expect(await checkMacTicket(key, call, t.replace(mac, mac.replace("1", "9")), 1_700_000_000_000)).toBeNull()
    expect(await checkMacTicket(key, call, t, 1_700_000_000_000 + 61_000)).toBeNull()
  })
  it("runs on a built-in key only on dev and test", () => {
    expect(roomKey({ ENVIRONMENT: "test" })).toBeTruthy()
    expect(roomKey({ ENVIRONMENT: "prod" })).toBeNull()
    expect(roomKey({ ENVIRONMENT: "prod", CHIEF_PHONE_ROOM_KEY: "s" })).toBe("s")
  })
})

describe("carriers", () => {
  it("is not configured without a provider, or without its secrets", () => {
    expect(carrierFor({ ENVIRONMENT: "prod" })).toBeNull()
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "sim" })).toBeNull()
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "twilio", TWILIO_AUTH_TOKEN: "t" })).toBeNull()
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "twilio", TWILIO_ACCOUNT_SID: `AC${"0".repeat(32)}` })).toBeNull()
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "elsewhere", CHIEF_PHONE_SIM_KEY: "k" })).toBeNull()
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "sim", CHIEF_PHONE_SIM_KEY: "k" })?.name).toBe("sim")
    expect(carrierFor({ ENVIRONMENT: "prod", CHIEF_PHONE_PROVIDER: "twilio", TWILIO_ACCOUNT_SID: `AC${"0".repeat(32)}`, TWILIO_AUTH_TOKEN: "t" })?.name).toBe("twilio")
  })

  it("the simulator picks fictional numbers, the same for the same seed", async () => {
    const sim = simCarrier("k")
    const a = await sim.provision({ seed: "s", attempt: 0, voiceUrl: "x" })
    expect(a.number).toMatch(/^\+1555010\d{4}$/)
    expect((await sim.provision({ seed: "s", attempt: 0, voiceUrl: "x" })).number).toBe(a.number)
    expect(sim.signingKey).toBe("k")
  })

  it("the live carrier buys, releases and fetches only its own recordings", async () => {
    const sid = `AC${"a".repeat(32)}`
    const seen: Array<{ method: string; url: string; body: string; auth: string | null }> = []
    const fake = async (req: Request) => {
      seen.push({ method: req.method, url: req.url, body: await req.text(), auth: req.headers.get("authorization") })
      if (req.url.includes("AvailablePhoneNumbers")) return Response.json({ available_phone_numbers: [{ phone_number: "+14155550199" }] })
      if (req.url.endsWith("IncomingPhoneNumbers.json")) return Response.json({ sid: `PN${"b".repeat(32)}`, phone_number: "+14155550199" })
      if (req.url.endsWith(".wav")) return new Response(new Uint8Array([1, 2, 3]))
      return new Response(null, { status: 204 })
    }
    const live = twilioCarrier(sid, "tok", fake)
    const got = await live.provision({ areaCode: "415", seed: "s", attempt: 0, voiceUrl: "https://api.example/v1/chief-phone/hooks/voice" })
    expect(got).toEqual({ number: "+14155550199", ref: `PN${"b".repeat(32)}` })
    expect(seen[0]!.url).toContain("AreaCode=415")
    expect(new URLSearchParams(seen[1]!.body).get("VoiceUrl")).toBe("https://api.example/v1/chief-phone/hooks/voice")
    expect(seen[1]!.auth).toBe(`Basic ${btoa(`${sid}:tok`)}`)
    await live.release(got.ref)
    expect(seen[2]).toMatchObject({ method: "DELETE", url: `https://api.twilio.com/2010-04-01/Accounts/${sid}/IncomingPhoneNumbers/${got.ref}.json` })
    const own = `https://api.twilio.com/2010-04-01/Accounts/${sid}/Recordings/RE${"c".repeat(32)}`
    expect(await live.recording(new Map([["RecordingUrl", own]]), null)).toEqual(new Uint8Array([1, 2, 3]))
    expect(await live.recording(new Map([["RecordingUrl", "https://elsewhere.example/Recordings/x"]]), null)).toBeNull()
    expect(seen).toHaveLength(4)
  })
})

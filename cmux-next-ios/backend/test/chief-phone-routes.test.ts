import { describe, expect, it } from "vitest"
import { call } from "./helpers.ts"
import { hook, newUser, OWNER_PHONE, provision, verifiedUser } from "./chief-phone-helpers.ts"

// Chief phone app routes and the decision webhooks (PROTOCOL.md "Chief phone"), on the simulator carrier.

describe("number", () => {
  it("starts off, provisions one fictional number, refuses a second, and releases it", async () => {
    const u = await newUser()
    const first = await call("GET", "/v1/me/chief-phone", u.tok)
    expect(first).toMatchObject({
      status: 200,
      json: { configured: true, provider: "sim", state: "off", number: null, owner: null, verify: null, mac: { online: false, reason: "no_mac" }, voicemail: { waiting: 0 }, recent: [] }
    })
    const got = await call("POST", "/v1/me/chief-phone/number", u.tok, { area_code: "415" })
    expect(got.json).toMatchObject({ state: "active", number: expect.stringMatching(/^\+1555010\d{4}$/) })
    expect((await call("POST", "/v1/me/chief-phone/number", u.tok, {})).json.error.code).toBe("chief_phone.has_number")
    expect((await call("POST", "/v1/me/chief-phone/number", u.tok, { area_code: "12" })).status).toBe(400)
    const gone = await call("DELETE", "/v1/me/chief-phone/number", u.tok)
    expect(gone.json).toMatchObject({ state: "off", number: null })
    // The released number rings nobody now.
    expect((await hook("voice", { To: got.json.number, From: OWNER_PHONE, CallSid: "CA1" })).text).toContain("This number isn&apos;t taking calls right now.")
  })

  it("two users never share a number", async () => {
    const [a, b] = [await newUser(), await newUser()]
    expect(await provision(a.tok)).not.toBe(await provision(b.tok))
  })

  it("allows 3 provisions a day", async () => {
    const u = await newUser()
    for (let i = 0; i < 3; i++) {
      await provision(u.tok)
      await call("DELETE", "/v1/me/chief-phone/number", u.tok)
    }
    const fourth = await call("POST", "/v1/me/chief-phone/number", u.tok, {})
    expect(fourth).toMatchObject({ status: 429, json: { error: { code: "rate_limited" } } })
  })

  it("needs a bearer", async () => {
    expect((await call("GET", "/v1/me/chief-phone", undefined)).status).toBe(401)
  })
})

describe("owner verification by calling in", () => {
  it("verifies the owner who calls from that phone and types the code", async () => {
    const u = await verifiedUser()
    const state = await call("GET", "/v1/me/chief-phone", u.tok)
    expect(state.json.owner).toEqual({ number_masked: "+14••• ••0123", verified: true })
    expect(state.json.verify).toBeNull()
    expect(JSON.stringify(state.json)).not.toContain(OWNER_PHONE)
  })

  it("asks again on a wrong code, and gives up after 5 tries", async () => {
    const u = await newUser()
    const number = await provision(u.tok)
    const code = (await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })).json.verify.code as string
    const wrong = code === "000000" ? "111111" : "000000"
    for (let i = 0; i < 4; i++) expect((await hook("verify", { To: number, From: OWNER_PHONE, CallSid: "CA", Digits: wrong })).text).toContain("That code didn&apos;t work. Try again.")
    expect((await hook("verify", { To: number, From: OWNER_PHONE, CallSid: "CA", Digits: wrong })).text).toContain("Start again in the cmux app.")
    // Spent: the right code no longer verifies, and a call from that phone is not taken.
    expect((await hook("verify", { To: number, From: OWNER_PHONE, CallSid: "CA", Digits: code })).text).toContain("isn&apos;t taking calls")
    expect((await hook("voice", { To: number, From: OWNER_PHONE, CallSid: "CA2" })).text).toContain("isn&apos;t taking calls")
  })

  it("takes only another phone's code from that phone, and 3 starts an hour", async () => {
    const u = await newUser()
    const number = await provision(u.tok)
    expect((await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: "415 555" })).status).toBe(400)
    const code = (await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })).json.verify.code
    expect((await hook("verify", { To: number, From: "+15005550006", CallSid: "CA", Digits: code })).text).toContain("isn&apos;t taking calls")
    await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })
    await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })
    expect((await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })).status).toBe(429)
  })

  it("needs a number first", async () => {
    const u = await newUser()
    expect((await call("POST", "/v1/me/chief-phone/owner", u.tok, { number: OWNER_PHONE })).json.error.code).toBe("chief_phone.no_number")
  })
})

describe("callers", () => {
  it("refuses anyone but the owner with one fixed line, then silently after 5 a day", async () => {
    const u = await verifiedUser()
    for (let i = 0; i < 5; i++) {
      const r = await hook("voice", { To: u.number, From: "+15005550006", CallSid: `CAr${i}` })
      expect(r.text).toContain("<Say>This number only takes calls from its owner.</Say><Hangup/>")
    }
    expect((await hook("voice", { To: u.number, From: "+15005550006", CallSid: "CAr5" })).text).toContain("<Reject/>")
    // Another caller still hears the line.
    expect((await hook("voice", { To: u.number, From: "+15005550007", CallSid: "CAr6" })).text).toContain("only takes calls from its owner")
    const recent = (await call("GET", "/v1/me/chief-phone", u.tok)).json.recent
    expect(recent.filter((c: any) => c.kind === "refused")).toHaveLength(7)
  })

  it("a paused number is not taking calls, and resumes", async () => {
    const u = await verifiedUser()
    expect((await call("PUT", "/v1/me/chief-phone", u.tok, { enabled: false })).json.state).toBe("paused")
    expect((await hook("voice", { To: u.number, From: OWNER_PHONE, CallSid: "CAp" })).text).toContain("This number isn&apos;t taking calls right now.")
    expect((await call("PUT", "/v1/me/chief-phone", u.tok, { enabled: true })).json.state).toBe("active")
    expect((await hook("voice", { To: u.number, From: OWNER_PHONE, CallSid: "CAp2" })).text).toContain("<Record")
  })

  it("an unknown number names nobody", async () => {
    const r = await hook("voice", { To: "+15550109999", From: OWNER_PHONE, CallSid: "CAu" })
    expect(r.text).toBe(`<?xml version="1.0" encoding="UTF-8"?><Response><Say>This number isn&apos;t taking calls right now.</Say><Hangup/></Response>`)
  })

  it("a missing or bad signature is a bare 403, checked before anything", async () => {
    const u = await verifiedUser()
    for (const opts of [{ signature: null }, { signature: "AAAA" }, { key: "another-key" }]) {
      const r = await hook("voice", { To: u.number, From: OWNER_PHONE, CallSid: "CAx" }, opts)
      expect(r).toEqual({ status: 403, text: "" })
    }
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.recent).toEqual([])
  })
})

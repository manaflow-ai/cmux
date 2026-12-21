import { exportPKCS8, generateKeyPair } from "jose"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { afterEach, describe, expect, it, vi } from "vitest"
import { env } from "cloudflare:workers"
import worker from "../src/index.ts"
import { contentState, HEADLINES, MAX_ACTIVITY_MACS, START_WINDOW_MS, updatePayload } from "../src/live-activity.ts"
import { call, register, token } from "./helpers.ts"

// PROTOCOL.md "Live Activities": the phone registers its activity tokens with its push registration, and each
// notify also updates (or starts) the Mac's activity on the phones the alert reaches, with fixed words only.

const hex = (seed: number, bytes = 80) => seed.toString(16).padStart(2, "0").repeat(bytes).slice(0, bytes * 2)
/** A device token of its own per phone: a token APNs drops is dropped for every registration that has it. */
const deviceToken = () => Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, "0")).join("")
const TOPIC = "dev.cmux.mobile"

afterEach(() => vi.restoreAllMocks())

interface Sent {
  token: string
  headers: Record<string, string>
  body: any
}

/** APNs on production, answering each token as `answers` says (200 otherwise). */
const apns = async (answers: Map<string, { status: number; reason?: string }> = new Map()) => {
  const { privateKey } = await generateKeyPair("ES256", { extractable: true })
  const apnsEnv = { ...env, APNS_KEY_P8: await exportPKCS8(privateKey), APNS_KEY_ID: "KEY123", APNS_TEAM_ID: "TEAM123" }
  const sent: Array<Sent> = []
  const realFetch = globalThis.fetch
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const req = input instanceof Request ? input : new Request(String(input), init)
    const prefix = "https://api.push.apple.com/3/device/"
    if (req.url.startsWith(prefix)) {
      const tok = req.url.slice(prefix.length)
      sent.push({ token: tok, headers: Object.fromEntries(req.headers), body: await req.json() })
      const a = answers.get(tok)
      return a && a.status !== 200 ? new Response(JSON.stringify({ reason: a.reason }), { status: a.status }) : new Response(null, { status: 200 })
    }
    return realFetch(input, init)
  })
  const notify = async (t: string, mac: string, body: unknown) => {
    const ctx = createExecutionContext()
    const res = await worker.fetch(
      new Request(`https://api.test/v1/devices/${mac}/notify`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${t}` }, body: JSON.stringify(body) }),
      apnsEnv as unknown as Parameters<typeof worker.fetch>[1],
      ctx
    )
    await waitOnExecutionContext(ctx)
    return { status: res.status, json: (await res.json()) as any }
  }
  const activity = () => sent.filter((s) => s.headers["apns-push-type"] === "liveactivity")
  const alerts = () => sent.filter((s) => s.headers["apns-push-type"] === "alert")
  return { sent, notify, activity, alerts }
}

/** A person with one Mac and one phone registered for every kind, with `liveActivities` as given. */
const person = async (name: string, liveActivities?: (mac: string) => unknown, extra: Record<string, unknown> = {}) => {
  const t = await token(name)
  const mac = await register(t, "mac", `personal-${name}`, "Studio")
  const phone = await register(t, "phone", `personal-${name}`)
  const tok = deviceToken()
  const body = { token: tok, environment: "production", topic: TOPIC, ...extra, ...(liveActivities ? { liveActivities: liveActivities(mac) } : {}) }
  const r = await call("PUT", `/v1/devices/${phone}/push`, t, body)
  expect(r.status).toBe(200)
  return { t, mac, phone, tok, put: r.json }
}

describe("headlines and content-state", () => {
  it("writes only the Swift Headline enum's words without an agent", () => {
    const swift = JSON.parse((env as unknown as { TEST_SWIFT_HEADLINES: string }).TEST_SWIFT_HEADLINES) as Array<string>
    expect(swift.length).toBeGreaterThan(0)
    for (const words of [HEADLINES.needsYou, HEADLINES.done, HEADLINES.failed]) expect(swift).toContain(words)
  })

  it("builds the state per kind, in Unix seconds", () => {
    const now = 1_800_000_000_000
    expect(contentState({ kind: "question", eventId: "e1" }, now)).toEqual({ phase: "needsYou", headline: "An agent needs you", waiting: 1, ask: { eventID: "e1", kind: "question" }, updatedAt: 1_800_000_000 })
    expect(contentState({ kind: "permission", eventId: "e2" }, now)).toMatchObject({ phase: "needsYou", ask: { eventID: "e2", kind: "permission" } })
    expect(contentState({ kind: "completed", eventId: "e3" }, now)).toEqual({ phase: "done", headline: "Finished", waiting: 0, updatedAt: 1_800_000_000 })
    expect(contentState({ kind: "failed", eventId: "e4" }, now)).toEqual({ phase: "failed", headline: "An agent stopped with an error", waiting: 0, updatedAt: 1_800_000_000 })
    expect(contentState({ kind: "chief", eventId: "e5" }, now)).toMatchObject({ phase: "done", headline: "Chief replied" })
    const p = updatePayload({ kind: "question", eventId: "e1" }, now)
    expect(p.aps).toMatchObject({ timestamp: 1_800_000_000, event: "update", "stale-date": 1_800_003_600 })
    expect(p.aps).not.toHaveProperty("alert")
  })
})

describe("registration", () => {
  it("stores and echoes the tokens, lowercased, keeping only the caller's Macs", async () => {
    const t = await token("la-reg")
    const mac = await register(t, "mac", "personal-la-reg")
    const phone = await register(t, "phone", "personal-la-reg")
    const other = await register(await token("la-reg-other"), "mac", "personal-la-reg-other")
    const r = await call("PUT", `/v1/devices/${phone}/push`, t, {
      token: deviceToken(),
      environment: "production",
      topic: TOPIC,
      liveActivities: { pushToStart: hex(1).toUpperCase(), activities: { [mac.toUpperCase()]: hex(2), [other]: hex(3) } }
    })
    expect(r.status).toBe(200)
    expect(r.json.push.liveActivities).toEqual({ pushToStart: hex(1), activities: { [mac]: hex(2) } })
  })

  it("refuses malformed tokens and too many Macs, and changes nothing", async () => {
    const t = await token("la-bad")
    const phone = await register(t, "phone", "personal-la-bad")
    const base = { token: deviceToken(), environment: "production", topic: TOPIC }
    for (const liveActivities of [
      "x",
      { pushToStart: "zz" },
      { pushToStart: "ab".repeat(10) },
      { activities: { "not-a-uuid": hex(1) } },
      { activities: { [crypto.randomUUID()]: 5 } },
      { activities: Object.fromEntries(Array.from({ length: MAX_ACTIVITY_MACS + 1 }, (_, i) => [crypto.randomUUID(), hex(i)])) }
    ]) {
      const r = await call("PUT", `/v1/devices/${phone}/push`, t, { ...base, liveActivities })
      expect(r.status, JSON.stringify(liveActivities).slice(0, 80)).toBe(400)
    }
    const devices = await call("GET", "/v1/me/devices", t)
    expect(devices.json.devices.find((d: any) => d.deviceId === phone).push).toBe(false)
  })

  it("keeps the tokens when a later registration leaves them out, and forgets them on null", async () => {
    const { t, mac, phone, tok } = await person("la-keep", (m) => ({ activities: { [m]: hex(4) } }))
    const { notify, activity } = await apns()
    // An older build's PUT (no field) keeps them.
    expect((await call("PUT", `/v1/devices/${phone}/push`, t, { token: tok, environment: "production", topic: TOPIC })).json.push).not.toHaveProperty("liveActivities")
    await notify(t, mac, { eventId: "k-1", kind: "completed" })
    expect(activity().map((s) => s.token)).toEqual([hex(4)])
    const cleared = await call("PUT", `/v1/devices/${phone}/push`, t, { token: tok, environment: "production", topic: TOPIC, liveActivities: null })
    expect(cleared.json.push.liveActivities).toEqual({ pushToStart: null, activities: {} })
    await notify(t, mac, { eventId: "k-2", kind: "failed" })
    expect(activity()).toHaveLength(1)
  })
})

describe("notify updates the Mac's activity", () => {
  it("sends a liveactivity push beside the alert, priority 10 for an ask, no alert in it", async () => {
    const { t, mac, tok } = await person("la-ask", (m) => ({ activities: { [m]: hex(5) } }))
    const { notify, activity, alerts } = await apns()
    const r = await notify(t, mac, { eventId: "ask-1", kind: "question", agent: "Claude", title: "Which branch?" })
    expect(r.json).toMatchObject({ configured: true, sent: 1, failed: 0, dropped: 0 })
    expect(alerts().map((s) => s.token)).toEqual([tok])
    const [la] = activity()
    expect(la!.token).toBe(hex(5))
    expect(la!.headers).toMatchObject({ "apns-push-type": "liveactivity", "apns-topic": `${TOPIC}.push-type.liveactivity`, "apns-priority": "10" })
    expect(la!.body.aps).toMatchObject({ event: "update", "content-state": { phase: "needsYou", headline: "An agent needs you", waiting: 1, ask: { eventID: "ask-1", kind: "question" } } })
    expect(la!.body.aps).not.toHaveProperty("alert")
    expect(la!.body.aps["stale-date"]).toBeGreaterThan(la!.body.aps.timestamp)
    // Fixed words only: nothing the Mac sent reaches the activity.
    expect(JSON.stringify(la!.body)).not.toMatch(/Claude|Which branch/)
  })

  it("updates with priority 5 for a finished turn and 10 for an error; a terminal notification never", async () => {
    const { t, mac } = await person("la-kinds", (m) => ({ activities: { [m]: hex(6) } }))
    const { notify, activity } = await apns()
    await notify(t, mac, { eventId: "c-1", kind: "completed", sessionId: "s1" })
    await notify(t, mac, { eventId: "f-1", kind: "failed", sessionId: "s2" })
    await notify(t, mac, { eventId: "ch-1", kind: "chief", conversationId: "home" })
    await notify(t, mac, { eventId: "t-1", kind: "terminal", title: "build done" })
    const got = activity().map((s) => [s.headers["apns-priority"], s.body.aps["content-state"].phase, s.body.aps["content-state"].headline])
    expect(got).toEqual([
      ["5", "done", "Finished"],
      ["10", "failed", "An agent stopped with an error"],
      ["5", "done", "Chief replied"]
    ])
  })

  it("updates on a sealed notify with nothing of the box", async () => {
    const { t, mac, phone } = await person("la-sealed", (m) => ({ activities: { [m]: hex(7) } }))
    const { notify, activity, alerts } = await apns()
    const box = "S".repeat(600)
    const sig = "ab".repeat(64)
    const r = await notify(t, mac, { eventId: "sealed-1", kind: "permission", sealed: { [phone]: { box, sig } } })
    expect(r.json.sent).toBe(1)
    expect(alerts()[0]!.body.cmuxMobile).toMatchObject({ v: 3, box })
    const [la] = activity()
    expect(la!.body).toEqual({
      aps: {
        timestamp: expect.any(Number),
        event: "update",
        "content-state": { phase: "needsYou", headline: "An agent needs you", waiting: 1, ask: { eventID: "sealed-1", kind: "permission" }, updatedAt: expect.any(Number) },
        "stale-date": expect.any(Number)
      }
    })
    expect(JSON.stringify(la!.body)).not.toContain(box)
    expect(JSON.stringify(la!.body)).not.toContain(sig)
  })

  it("follows the phone's filters: a muted Mac or an unwanted kind updates nothing", async () => {
    const { t, mac } = await person("la-muted", (m) => ({ activities: { [m]: hex(8) } }), { kinds: ["question"] })
    const { notify, activity } = await apns()
    await notify(t, mac, { eventId: "u-1", kind: "completed" })
    expect(activity()).toHaveLength(0)
    const muted = await person("la-muted2", (m) => ({ activities: { [m]: hex(9) } }))
    await call("PUT", `/v1/devices/${muted.phone}/push`, muted.t, { token: muted.tok, environment: "production", topic: TOPIC, mutedMacs: [muted.mac] })
    await notify(muted.t, muted.mac, { eventId: "u-2", kind: "question" })
    expect(activity()).toHaveLength(0)
  })

  it("drops an activity token APNs reports gone, and the alert push and answer are unchanged", async () => {
    const { t, mac } = await person("la-gone", (m) => ({ activities: { [m]: hex(10) } }))
    const { notify, activity, alerts } = await apns(new Map([[hex(10), { status: 410, reason: "Unregistered" }]]))
    const first = await notify(t, mac, { eventId: "g-1", kind: "completed", sessionId: "a" })
    expect(first.json).toMatchObject({ configured: true, sent: 1, failed: 0, dropped: 0 })
    expect(first.json).not.toHaveProperty("failures")
    expect(activity()).toHaveLength(1)
    await notify(t, mac, { eventId: "g-2", kind: "failed", sessionId: "b" })
    // The device token stays registered: the second alert went out, the dead activity token was not tried.
    expect(alerts()).toHaveLength(2)
    expect(activity()).toHaveLength(1)
  })

  it("drops an activity token on ExpiredToken; keeps it on a key-level refusal", async () => {
    const expired = await person("la-expired", (m) => ({ activities: { [m]: hex(11) } }))
    const keyLevel = await person("la-keylevel", (m) => ({ activities: { [m]: hex(12) } }))
    const { notify, activity } = await apns(
      new Map([
        [hex(11), { status: 400, reason: "ExpiredToken" }],
        [hex(12), { status: 403, reason: "TopicDisallowed" }]
      ])
    )
    for (const p of [expired, keyLevel]) {
      await notify(p.t, p.mac, { eventId: "x-1", kind: "completed", sessionId: "a" })
      await notify(p.t, p.mac, { eventId: "x-2", kind: "failed", sessionId: "b" })
    }
    expect(activity().filter((s) => s.token === hex(11))).toHaveLength(1)
    expect(activity().filter((s) => s.token === hex(12))).toHaveLength(2)
  })
})

describe("push-to-start", () => {
  it("starts the Mac's activity on an ask when the phone has no activity for it, once per window", async () => {
    const { t, mac } = await person("la-start", () => ({ pushToStart: hex(13) }))
    const { notify, activity, alerts } = await apns()
    await notify(t, mac, { eventId: "s-1", kind: "question" })
    const [start] = activity()
    expect(start!.token).toBe(hex(13))
    expect(start!.headers).toMatchObject({ "apns-push-type": "liveactivity", "apns-topic": `${TOPIC}.push-type.liveactivity`, "apns-priority": "10" })
    expect(start!.body.aps).toMatchObject({
      event: "start",
      "attributes-type": "MacActivityAttributes",
      attributes: { macID: mac, macName: "Studio" },
      "content-state": { phase: "needsYou", ask: { eventID: "s-1", kind: "question" } },
      alert: { title: "Your agent has a question", body: "Studio" }
    })
    expect(start!.body.aps).not.toHaveProperty("sound")
    // A second ask inside the window: its alert goes, no second start.
    await notify(t, mac, { eventId: "s-2", kind: "permission" })
    expect(alerts()).toHaveLength(2)
    expect(activity()).toHaveLength(1)
    expect(START_WINDOW_MS).toBeGreaterThanOrEqual(60_000)
  })

  it("never starts for a finished turn, with previews off, or once the phone holds the Mac's activity", async () => {
    const done = await person("la-nostart", () => ({ pushToStart: hex(14) }))
    const hidden = await person("la-hidden", () => ({ pushToStart: hex(15) }), { previews: false })
    const running = await person("la-running", (m) => ({ pushToStart: hex(16), activities: { [m]: hex(17) } }))
    const { notify, activity } = await apns()
    await notify(done.t, done.mac, { eventId: "n-1", kind: "completed" })
    await notify(hidden.t, hidden.mac, { eventId: "n-2", kind: "question" })
    await notify(running.t, running.mac, { eventId: "n-3", kind: "question" })
    expect(activity().map((s) => [s.token, s.body.aps.event])).toEqual([[hex(17), "update"]])
  })

  it("starts per Mac: another Mac's ask starts its own activity", async () => {
    const { t, mac, phone } = await person("la-twomacs", () => ({ pushToStart: hex(18) }))
    const second = await register(t, "mac", "personal-la-twomacs", "Laptop")
    const { notify, activity } = await apns()
    await notify(t, mac, { eventId: "m-1", kind: "question" })
    await notify(t, second, { eventId: "m-2", kind: "question" })
    expect(activity().map((s) => s.body.aps.attributes.macID)).toEqual([mac, second])
    expect(phone).toBeTruthy()
  })
})

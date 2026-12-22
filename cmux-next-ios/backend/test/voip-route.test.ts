import { exportPKCS8, generateKeyPair } from "jose"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { env } from "cloudflare:workers"
import worker from "../src/index.ts"
import { sendVoip, VOIP_RING_WINDOW_MS } from "../src/push.ts"
import { resetSchemaProbe, type MysqlConn } from "../src/store-mysql.ts"
import { memoryStore } from "../src/store.ts"
import { token } from "./helpers.ts"

// PROTOCOL.md "Ringing the phone": an agent's question or permission request rings the owner's phones with a VoIP
// push, off unless VOIP_PUSH_ENABLED is 1, and never at the cost of the alert.

const TOPIC = "dev.cmux.mobile"
type Vars = Record<string, unknown>
let apnsVars: Vars = {}
let on: Vars = {}
let seq = 0

interface Push { host: string; token: string; headers: Headers; body: any }
let pushes: Array<Push> = []
let answer: (p: Push, signal: AbortSignal) => Response | Promise<Response> = () => new Response(null, { status: 200 })
const rings = () => pushes.filter((p) => p.headers.get("apns-push-type") === "voip")
const alerts = () => pushes.filter((p) => p.headers.get("apns-push-type") === "alert")

beforeEach(async () => {
  const { privateKey } = await generateKeyPair("ES256", { extractable: true })
  apnsVars = { APNS_KEY_P8: await exportPKCS8(privateKey), APNS_KEY_ID: `KEY${++seq}`, APNS_TEAM_ID: "TEAM123" }
  on = { ...apnsVars, VOIP_PUSH_ENABLED: "1" }
  pushes = []
  answer = () => new Response(null, { status: 200 })
  const realFetch = globalThis.fetch
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const req = input instanceof Request ? input : new Request(String(input), init)
    const url = new URL(req.url)
    if (!/^api\.(sandbox\.)?push\.apple\.com$/.test(url.host)) return realFetch(input, init)
    const p = { host: url.host, token: url.pathname.split("/").pop()!, headers: req.headers, body: await req.json() }
    pushes.push(p)
    return answer(p, req.signal)
  })
})
afterEach(() => vi.restoreAllMocks())

const callWith = async (vars: Vars, method: string, path: string, tok: string, body?: unknown, space = "") => {
  const ctx = createExecutionContext()
  const res = await worker.fetch(
    new Request(`https://api.test${path}`, {
      method,
      headers: { "content-type": "application/json", authorization: `Bearer ${tok}`, ...(space ? { "x-cmux-build-space": space } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) })
    }),
    { ...env, ...vars } as unknown as Parameters<typeof worker.fetch>[1],
    ctx
  )
  await waitOnExecutionContext(ctx)
  return { status: res.status, json: (await res.json()) as any }
}

const person = async (name: string) => {
  const t = await token(name)
  const register = async (kind: "mac" | "phone", space = "") => {
    const deviceId = crypto.randomUUID()
    expect((await callWith({}, "POST", "/v1/devices", t, { deviceId, kind, name: `Secret ${kind}`, teamId: `personal-${name}` }, space)).status).toBe(200)
    return deviceId
  }
  const hex = () => (++seq).toString(16).padStart(64, "0")
  /** Registers PHONE to ring; answers its VoIP token. */
  const voip = async (phone: string, more: object = {}, space = "") => {
    const tok = hex()
    expect((await callWith(on, "PUT", `/v1/devices/${phone}/voip`, t, { token: tok, environment: "production", topic: TOPIC, ...more }, space)).status).toBe(200)
    return tok
  }
  const alert = async (phone: string, kinds = ["question", "permission", "completed"]) => {
    const tok = hex()
    expect((await callWith(on, "PUT", `/v1/devices/${phone}/push`, t, { token: tok, environment: "production", topic: TOPIC, kinds })).status).toBe(200)
    return tok
  }
  const notify = (mac: string, body: object = {}, vars: Vars = on, space = "") =>
    callWith(vars, "POST", `/v1/devices/${mac}/notify`, t, { eventId: `e-${++seq}`, kind: "question", ...body }, space)
  return { t, register, voip, alert, notify, owner: name }
}

describe("VoIP registration", () => {
  it("is off by default: PUT answers voip_disabled, health is unchanged, DELETE still works", async () => {
    const p = await person("voip-off")
    const phone = await p.register("phone")
    const body = { token: "ab".repeat(32), environment: "production", topic: TOPIC }
    for (const vars of [apnsVars, { ...apnsVars, VOIP_PUSH_ENABLED: "0" }, { ...apnsVars, VOIP_PUSH_ENABLED: "true" }])
      expect(await callWith(vars, "PUT", `/v1/devices/${phone}/voip`, p.t, body)).toMatchObject({ status: 503, json: { error: { code: "voip_disabled" } } })
    expect(await memoryStore().listOwnerVoip("", p.owner)).toEqual([])
    expect(await callWith({}, "DELETE", `/v1/devices/${phone}/voip`, p.t)).toEqual({ status: 200, json: { deleted: true } })
    expect((await callWith({}, "GET", "/v1/health", p.t)).json.capabilities).not.toContain("voip-push-v1")
    expect((await callWith(on, "GET", "/v1/health", p.t)).json.capabilities).toContain("voip-push-v1")
  })

  it("takes only the owner's phone, with a valid token, environment, topic and mutedMacs", async () => {
    const p = await person("voip-reg")
    const other = await person("voip-reg-other")
    const [phone, mac, theirs] = [await p.register("phone"), await p.register("mac"), await other.register("phone")]
    const body = { token: "AB".repeat(32), environment: "sandbox", topic: TOPIC, mutedMacs: [mac.toUpperCase(), mac] }
    const put = (id: string, b: object, method = "PUT") => callWith(on, method, `/v1/devices/${id}/voip`, p.t, b)
    expect(await put(phone, body)).toEqual({ status: 200, json: { voip: { environment: "sandbox", topic: TOPIC, mutedMacs: [mac], updatedAt: expect.any(String) } } })
    expect((await memoryStore().listOwnerVoip("", p.owner))[0]).toMatchObject({ deviceId: phone, token: "ab".repeat(32) })
    expect((await put(mac, body)).status).toBe(400)
    expect((await put(theirs, body)).status).toBe(403)
    expect((await put(theirs, body, "DELETE")).status).toBe(403)
    expect((await put(crypto.randomUUID(), body)).status).toBe(404)
    for (const bad of [{ token: "xyz" }, { environment: "beta" }, { topic: "com.evil.app" }, { topic: `${TOPIC}.voip` }, { mutedMacs: ["not-a-mac"] }, { mutedMacs: Array(65).fill(mac) }])
      expect((await put(phone, { ...body, ...bad })).status).toBe(400)
    // It is not an alert registration.
    expect((await callWith(on, "GET", "/v1/me/devices", p.t)).json.devices.find((d: any) => d.deviceId === phone).push).toBe(false)
  })

  it("goes with its device, its account and its build space", async () => {
    const p = await person("voip-gone")
    const [a, b] = [await p.register("phone"), await p.register("phone")]
    const dev = await p.register("phone", "dev:ring")
    await p.voip(a)
    await p.voip(b)
    const devToken = await p.voip(dev, {}, "dev:ring")
    const ids = async (space = "") => (await memoryStore().listOwnerVoip(space, p.owner)).map((r) => r.deviceId)
    // Another space neither rings nor deletes it.
    expect((await callWith(on, "DELETE", `/v1/devices/${dev}/voip`, p.t)).status).toBe(404)
    const mac = await p.register("mac")
    await p.notify(mac)
    expect(rings()).toHaveLength(2)
    expect(rings().some((r) => r.token === devToken)).toBe(false)
    expect((await callWith({}, "DELETE", `/v1/devices/${a}`, p.t)).status).toBe(200)
    expect(await ids()).toEqual([b])
    // The same owner's device moves to the space that registers it, with its VoIP token.
    await callWith({}, "POST", "/v1/devices", p.t, { deviceId: b, kind: "phone", name: "b", teamId: `personal-${p.owner}` }, "dev:ring")
    expect(await ids()).toEqual([])
    expect((await ids("dev:ring")).sort()).toEqual([b, dev].sort())
    // Account deletion clears every space, though ringing is off.
    expect((await callWith({}, "DELETE", "/v1/me", p.t)).status).toBe(200)
    expect(await ids("dev:ring")).toEqual([])
  })
})

describe("ringing from notify", () => {
  it("sends the exact VoIP request, with no agent text or name in it, and the alert beside it", async () => {
    const now = 1_797_900_000_500
    vi.spyOn(Date, "now").mockReturnValue(now)
    const p = await person("voip-exact")
    const [mac, phone] = [await p.register("mac"), await p.register("phone")]
    const [ringToken, alertToken] = [await p.voip(phone), await p.alert(phone)]
    const r = await p.notify(mac, {
      eventId: "evt-1", kind: "permission", sessionId: "s1", workspaceId: "w1", tabId: "t1", permissionId: "perm1", agent: "Secret agent", place: "Secret place",
      workspace: "Secret workspace", title: "Secret title", body: "Secret body", tail: ["Secret tail"], options: [{ id: "o1", label: "Secret option" }]
    })
    expect(r).toMatchObject({ status: 200, json: { configured: true, sent: 1, failed: 0, dropped: 0, voip: { sent: 1, failed: 0, dropped: 0 } } })
    expect(r.json.voip).not.toHaveProperty("coalesced")
    expect(alerts().map((a) => a.token)).toEqual([alertToken])
    const [ring] = rings()
    expect(ring).toMatchObject({ host: "api.push.apple.com", token: ringToken })
    const { authorization, ...headers } = Object.fromEntries(ring!.headers)
    expect(headers).toEqual({
      "apns-topic": "dev.cmux.mobile.voip",
      "apns-push-type": "voip",
      "apns-priority": "10",
      "apns-expiration": String(Math.floor(now / 1000) + 30),
      "content-type": "application/json"
    })
    // One provider token for both sends.
    expect(authorization).toMatch(/^bearer /)
    expect(authorization).toBe(alerts()[0]!.headers.get("authorization"))
    expect(ring!.body).toEqual({ aps: {}, cmuxCall: { v: 1, kind: "permission", eventId: "evt-1", mac, sessionId: "s1", workspaceId: "w1" } })
    expect(JSON.stringify(ring!.body)).not.toContain("Secret")
  })

  it("rings a phone that has only a VoIP registration, and keeps its kinds wanted", async () => {
    const p = await person("voip-only")
    const [mac, phone] = [await p.register("mac"), await p.register("phone")]
    await p.voip(phone, { environment: "sandbox" })
    const r = await p.notify(mac)
    expect(r.json).toMatchObject({ sent: 0, failed: 0, dropped: 0, voip: { sent: 1, failed: 0, dropped: 0 }, wants: ["question", "permission"] })
    expect(rings()[0]).toMatchObject({ host: "api.sandbox.push.apple.com", body: { aps: {}, cmuxCall: { v: 1, kind: "question", eventId: expect.any(String), mac } } })
    // Another kind's answer says so too, or the Mac would stop sending questions.
    expect((await p.notify(mac, { kind: "completed", sessionId: "s" })).json.wants).toEqual(["question", "permission"])
  })

  it("does nothing while it is off, with registrations left from when it was on", async () => {
    const p = await person("voip-turned-off")
    const [mac, phone] = [await p.register("mac"), await p.register("phone")]
    await p.voip(phone)
    expect((await p.notify(mac, {}, apnsVars)).json).toEqual({ configured: true, sent: 0, failed: 0, dropped: 0, wants: [] })
    await p.alert(phone)
    const r = await p.notify(mac, {}, apnsVars)
    expect(r.json).toEqual({ configured: true, sent: 1, failed: 0, dropped: 0, wants: ["question", "permission", "completed"], batches: true })
    expect(rings()).toEqual([])
  })

  it("rings only for a question or a permission request, and not from a muted Mac", async () => {
    const p = await person("voip-kinds")
    const [mac, muted, phone] = [await p.register("mac"), await p.register("mac"), await p.register("phone")]
    await p.voip(phone, { mutedMacs: [muted] })
    for (const kind of ["completed", "failed", "chief", "terminal"]) expect((await p.notify(mac, { kind, sessionId: "s" })).json).not.toHaveProperty("voip")
    const r = await p.notify(muted)
    expect(r.json).not.toHaveProperty("voip")
    expect(r.json.wants).toEqual([])
    expect(rings()).toEqual([])
    // None of those used up the phone's window.
    expect((await p.notify(mac, { kind: "permission" })).json.voip).toEqual({ sent: 1, failed: 0, dropped: 0 })
  })

  it("rings one phone at most once in 5 minutes, whichever Mac asks and whatever else is pushed", async () => {
    let now = 1_797_900_000_000
    vi.spyOn(Date, "now").mockImplementation(() => now)
    const p = await person("voip-window")
    const [mac, mac2, phone] = [await p.register("mac"), await p.register("mac"), await p.register("phone")]
    await p.voip(phone)
    await p.alert(phone)
    expect((await p.notify(mac)).json.voip).toEqual({ sent: 1, failed: 0, dropped: 0 })
    // Past the 15 s turn-end window, a finished turn prunes the hub's rows: the ring's must survive it.
    now += 20_000
    expect((await p.notify(mac, { kind: "completed", sessionId: "s" })).json.sent).toBe(1)
    // The alert still goes out for a coalesced ring; another phone still rings.
    expect((await p.notify(mac2)).json).toMatchObject({ sent: 1, voip: { sent: 0, failed: 0, dropped: 0, coalesced: 1 } })
    await p.voip(await p.register("phone"))
    expect((await p.notify(mac)).json.voip).toEqual({ sent: 1, failed: 0, dropped: 0, coalesced: 1 })
    // A turn end's own window is still 15 s.
    expect((await p.notify(mac, { kind: "completed", sessionId: "s" })).json.coalesced).toBe(true)
    now += 15_000
    expect((await p.notify(mac, { kind: "completed", sessionId: "s" })).json.sent).toBe(1)
    now += VOIP_RING_WINDOW_MS - 35_000
    expect((await p.notify(mac)).json.voip).toEqual({ sent: 1, failed: 0, dropped: 0, coalesced: 1 })
    expect(rings()).toHaveLength(3)
  })

  it("rings on the lead, every phone of it, and never on a batch", async () => {
    const p = await person("voip-batch")
    const [mac, a, b] = [await p.register("mac"), await p.register("phone"), await p.register("phone")]
    const box = { box: "A".repeat(40), sig: "ab".repeat(64) }
    await p.voip(a)
    await p.voip(b)
    await p.alert(b)
    const batch = await p.notify(mac, { sealed: { [b]: box }, batch: 1 })
    expect(batch.json).toMatchObject({ sent: 1 })
    expect(batch.json).not.toHaveProperty("voip")
    expect(rings()).toEqual([])
    expect((await p.notify(mac, { sealed: { [a]: box }, batchedPhones: [b] })).json.voip).toEqual({ sent: 2, failed: 0, dropped: 0 })
  })

  it("forgets a dead VoIP token only, and never drops one for a key or topic refusal", async () => {
    const p = await person("voip-dead")
    const [mac, dead, live] = [await p.register("mac"), await p.register("phone"), await p.register("phone")]
    const deadToken = await p.voip(dead)
    await p.voip(live)
    await p.alert(dead)
    answer = (q) => (q.token === deadToken ? Response.json({ reason: "Unregistered" }, { status: 410 }) : new Response(null, { status: 200 }))
    expect((await p.notify(mac)).json).toMatchObject({ sent: 1, dropped: 0, voip: { sent: 1, failed: 0, dropped: 1 } })
    expect((await memoryStore().listOwnerVoip("", p.owner)).map((r) => r.deviceId)).toEqual([live])
    expect(await memoryStore().listOwnerPush("", p.owner)).toHaveLength(1)

    const q = await person("voip-topic")
    const [mac2, phone] = [await q.register("mac"), await q.register("phone")]
    await q.voip(phone)
    answer = () => Response.json({ reason: "TopicDisallowed" }, { status: 400 })
    expect((await q.notify(mac2)).json.voip).toEqual({ sent: 0, failed: 1, dropped: 0 })
    expect(await memoryStore().listOwnerVoip("", q.owner)).toHaveLength(1)
  })

  it("answers the alert's result whatever happens to the ring", async () => {
    const p = await person("voip-fails")
    const mac = await p.register("mac")
    const alertOnly = { sent: 1, failed: 0, dropped: 0 }
    const phone = async () => {
      const id = await p.register("phone")
      await p.voip(id)
      return id
    }
    await p.alert(await phone())
    const isRing = (q: Push) => q.headers.get("apns-push-type") === "voip"
    answer = (q) => (isRing(q) ? Response.json({}, { status: 500 }) : new Response(null, { status: 200 }))
    const refused = await p.notify(mac)
    expect(refused.json).toMatchObject({ ...alertOnly, voip: { sent: 0, failed: 1, dropped: 0 } })
    expect(refused.json).not.toHaveProperty("failures")
    await phone()
    answer = (q) => {
      if (isRing(q)) throw new Error("network down")
      return new Response(null, { status: 200 })
    }
    expect((await p.notify(mac)).json).toMatchObject({ ...alertOnly, voip: { sent: 0, failed: 1, dropped: 0, coalesced: 1 } })
  })

  it("gives up on a ring APNs never answers", async () => {
    const { APNS_KEY_P8, APNS_KEY_ID, APNS_TEAM_ID } = apnsVars as Record<string, string>
    answer = (_, signal) => new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)))
    const target = { deviceId: "d", space: "", ownerUserId: "o", token: "ab", environment: "production" as const, topic: TOPIC, mutedMacs: [], updatedAt: "" }
    const results = await sendVoip({ keyP8: APNS_KEY_P8!, keyId: APNS_KEY_ID!, teamId: APNS_TEAM_ID! }, [target], { kind: "question", eventId: "e", macId: "m" }, Date.now(), fetch, 50)
    expect(results).toMatchObject([{ outcome: "failed", status: 0 }])
  })
})

describe("notify on MySQL", () => {
  const MAC = "7b0c1f7e-0000-4000-8000-00000000000a"
  const at = "2026-12-22 00:00:00.000"
  /** One Mac and one phone with an alert token. The VoIP table is missing, or (BROKEN) passes the probe and then fails. */
  const conn = (statements: Array<string>, broken = false): MysqlConn => ({
    async query(sql) {
      statements.push(sql)
      if (sql.includes("mobile_voip_push_tokens") && !(broken && sql.endsWith("LIMIT 0"))) throw Object.assign(new Error("no VoIP table"), { errno: 1146 })
      if (sql.startsWith("SELECT * FROM mobile_devices"))
        return [[{ device_id: MAC, space: "", owner_user_id: "voip-mysql", team_id: "t", kind: "mac", name: "m", wg_public_key: null, machine_id: null, model_kind: null, created_at: at, updated_at: at, last_seen_at: null }], []]
      if (sql.startsWith("SELECT * FROM mobile_push_tokens"))
        return [[{ device_id: "p", space: "", owner_user_id: "voip-mysql", token: "aa", environment: "production", topic: TOPIC, kinds: "question", muted_macs: null, previews: 1, updated_at: at }], []]
      return [[], []]
    },
    async end() {}
  })
  beforeEach(() => resetSchemaProbe())

  it("works without the table while ringing is off, and never names it", async () => {
    const statements: Array<string> = []
    const r = await callWith({ ...apnsVars, TEST_MYSQL_CONN: conn(statements) }, "POST", `/v1/devices/${MAC}/notify`, await token("voip-mysql"), { eventId: "e", kind: "question" })
    expect(r).toEqual({ status: 200, json: { configured: true, sent: 1, failed: 0, dropped: 0, wants: ["question"], batches: true } })
    expect(statements.some((s) => s.includes("voip"))).toBe(false)
  })

  it("still sends the alert when the VoIP registrations cannot be read", async () => {
    const r = await callWith({ ...on, TEST_MYSQL_CONN: conn([], true) }, "POST", `/v1/devices/${MAC}/notify`, await token("voip-mysql"), { eventId: "e2", kind: "question" })
    expect(r).toMatchObject({ status: 200, json: { sent: 1, failed: 0 } })
    expect(r.json).not.toHaveProperty("voip")
  })
})

import { exportPKCS8, generateKeyPair } from "jose"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest"
import { env } from "cloudflare:workers"
import worker from "../src/index.ts"
import { resetSchemaProbe, resetWidgetSchemaLog, type MysqlConn } from "../src/store-mysql.ts"
import { register, token } from "./helpers.ts"

// PROTOCOL.md "Widget push" (`widget-push-v1`): the phone registers its WidgetKit token and read key hash, the Mac
// leaves one sealed slice per phone, the Worker wakes the widgets, and the widget extension reads the slices back.

const SIG = "ab".repeat(64)
const TOPIC = "dev.cmux.mobile"
const APPLE = /^https:\/\/api(\.sandbox)?\.push\.apple\.com\/3\/device\//

type Sent = { url: string; headers: Record<string, string>; body: string }
let apnsEnv: Record<string, unknown>
/** What APNs answers each send; default 200. */
let apnsAnswer: () => Response
let sent: Array<Sent>

beforeAll(async () => {
  const { privateKey } = await generateKeyPair("ES256", { extractable: true })
  apnsEnv = { ...(env as object), WIDGET_PUSH: "on", APNS_KEY_P8: await exportPKCS8(privateKey), APNS_KEY_ID: "KEY123", APNS_TEAM_ID: "TEAM123" }
})

const fakeApns = () => {
  sent = []
  apnsAnswer = () => new Response(null, { status: 200 })
  const realFetch = globalThis.fetch
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const req = input instanceof Request ? input : new Request(String(input), init)
    if (APPLE.test(req.url)) {
      sent.push({ url: req.url, headers: Object.fromEntries(req.headers), body: await req.text() })
      return apnsAnswer()
    }
    return realFetch(input, init)
  })
}

afterEach(() => vi.restoreAllMocks())

const call = async (method: string, path: string, opts: { tok?: string; body?: unknown; auth?: string; env?: Record<string, unknown> } = {}) => {
  const ctx = createExecutionContext()
  const headers: Record<string, string> = { "content-type": "application/json" }
  if (opts.tok) headers.authorization = `Bearer ${opts.tok}`
  if (opts.auth) headers.authorization = opts.auth
  const res = await worker.fetch(
    new Request(`https://api.test${path}`, { method, headers, ...(opts.body === undefined ? {} : { body: typeof opts.body === "string" ? opts.body : JSON.stringify(opts.body) }) }),
    (opts.env ?? apnsEnv) as unknown as Parameters<typeof worker.fetch>[1],
    ctx
  )
  await waitOnExecutionContext(ctx)
  const text = await res.text()
  return { status: res.status, json: text ? (JSON.parse(text) as any) : undefined }
}

const b64url = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
const readKey = async () => {
  const key = crypto.getRandomValues(new Uint8Array(32))
  return { key: b64url(key), hash: b64url(new Uint8Array(await crypto.subtle.digest("SHA-256", key))) }
}
const pushToken = () => Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, "0")).join("")

/** A person with a Mac and a phone registered for widget pushes. */
const person = async (name: string, environment: "development" | "production" = "development") => {
  const tok = await token(name)
  const mac = await register(tok, "mac", `personal-${name}`)
  const phone = await register(tok, "phone", `personal-${name}`)
  const rk = await readKey()
  const wtoken = pushToken()
  const r = await call("PUT", `/v1/devices/${phone}/widget-push`, { tok, body: { token: wtoken, environment, topic: TOPIC, readKeyHash: rk.hash } })
  expect(r.status).toBe(204)
  return { tok, mac, phone, rk, wtoken }
}

const snapshot = (tok: string, mac: string, seq: number, sealed: Record<string, { box: string; sig: string }>, urgent = false) =>
  call("PUT", `/v1/devices/${mac}/widget-snapshot`, { tok, body: { seq, urgent, sealed } })
const read = (phone: string, key?: string) => call("GET", `/v1/widget-snapshot/${phone}`, key === undefined ? {} : { auth: `Widget ${key}` })

describe("widget push flag", () => {
  it("answers every widget route 404 widget_push.off while WIDGET_PUSH is not on", async () => {
    const off = { ...(env as object), WIDGET_PUSH: "yes" }
    const tok = await token("wp-off")
    const mac = await register(tok, "mac", "personal-wp-off")
    const phone = await register(tok, "phone", "personal-wp-off")
    const rk = await readKey()
    for (const e of [env as unknown as Record<string, unknown>, off]) {
      const rs = [
        await call("PUT", `/v1/devices/${phone}/widget-push`, { tok, env: e, body: { token: pushToken(), environment: "production", topic: TOPIC, readKeyHash: rk.hash } }),
        await call("DELETE", `/v1/devices/${phone}/widget-push`, { tok, env: e }),
        await call("PUT", `/v1/devices/${mac}/widget-snapshot`, { tok, env: e, body: { seq: 1, sealed: { [phone]: { box: "AAAA", sig: SIG } } } }),
        await call("GET", `/v1/widget-snapshot/${phone}`, { env: e, auth: `Widget ${rk.key}` })
      ]
      for (const r of rs) {
        expect(r.status).toBe(404)
        expect(r.json.error.code).toBe("widget_push.off")
      }
    }
  })
})

describe("PUT /v1/devices/:deviceId/widget-push", () => {
  it("checks the bearer, the owner, the device kind and the body", async () => {
    const tok = await token("wp-reg")
    const mac = await register(tok, "mac", "personal-wp-reg")
    const phone = await register(tok, "phone", "personal-wp-reg")
    const other = await token("wp-reg-other")
    const { hash } = await readKey()
    const good = { token: pushToken(), environment: "production", topic: TOPIC, readKeyHash: hash }
    const put = (t: string | undefined, id: string, body: unknown) => call("PUT", `/v1/devices/${id}/widget-push`, { ...(t ? { tok: t } : {}), body })

    expect((await put(undefined, phone, good)).status).toBe(401)
    const notMine = await put(other, phone, good)
    expect(notMine.status).toBe(403)
    expect(notMine.json.error.code).toBe("not_owner")
    expect((await call("DELETE", `/v1/devices/${phone}/widget-push`, { tok: other })).status).toBe(403)
    expect((await put(tok, crypto.randomUUID(), good)).status).toBe(404)
    expect((await put(tok, mac, good)).status).toBe(400)
    expect((await put(tok, phone, { ...good, topic: "com.example.other" })).status).toBe(400)
    expect((await put(tok, phone, { ...good, environment: "sandbox" })).status).toBe(400)
    expect((await put(tok, phone, { ...good, token: "xyz" })).status).toBe(400)
    expect((await put(tok, phone, { ...good, readKeyHash: "short" })).status).toBe(400)
    const ok = await put(tok, phone, good)
    expect(ok.status).toBe(204)
    expect(ok.json).toBeUndefined()
  })

  it("DELETE forgets the token and the phone's slices", async () => {
    fakeApns()
    const p = await person("wp-del")
    expect((await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "AAAA", sig: SIG } })).json.stored).toBe(1)
    expect((await read(p.phone, p.rk.key)).json.slices).toHaveLength(1)
    expect((await call("DELETE", `/v1/devices/${p.phone}/widget-push`, { tok: p.tok })).status).toBe(204)
    expect((await read(p.phone, p.rk.key)).status).toBe(404)
    // Registered again, the phone starts with no slices.
    expect((await call("PUT", `/v1/devices/${p.phone}/widget-push`, { tok: p.tok, body: { token: p.wtoken, environment: "development", topic: TOPIC, readKeyHash: p.rk.hash } })).status).toBe(204)
    expect((await read(p.phone, p.rk.key)).json).toEqual({ slices: [] })
  })
})

describe("PUT /v1/devices/:macId/widget-snapshot", () => {
  it("keeps one slice per (phone, Mac), replaced only by a greater seq", async () => {
    fakeApns()
    const p = await person("wp-seq")
    const mac2 = await register(p.tok, "mac", "personal-wp-seq")
    expect((await snapshot(p.tok, p.mac, 10, { [p.phone]: { box: "TEN", sig: SIG } })).json.stored).toBe(1)
    expect((await snapshot(p.tok, mac2, 5, { [p.phone]: { box: "FIVE", sig: SIG } })).json.stored).toBe(1)
    const older = await snapshot(p.tok, p.mac, 9, { [p.phone]: { box: "NINE", sig: SIG } })
    expect(older.status).toBe(200)
    expect(older.json.stored).toBe(0)
    expect((await snapshot(p.tok, p.mac, 10, { [p.phone]: { box: "TENAGAIN", sig: SIG } })).json.stored).toBe(0)
    const byMac = () => read(p.phone, p.rk.key).then((r) => Object.fromEntries(r.json.slices.map((s: any) => [s.mac, s])))
    let slices = await byMac()
    expect(Object.keys(slices).sort()).toEqual([p.mac, mac2].sort())
    expect(slices[p.mac]).toMatchObject({ seq: 10, box: "TEN", sig: SIG })
    expect(slices[mac2]).toMatchObject({ seq: 5, box: "FIVE" })
    expect(Date.parse(slices[p.mac].storedAt)).toBeGreaterThan(0)
    expect((await snapshot(p.tok, p.mac, 11, { [p.phone]: { box: "ELEVEN", sig: SIG } })).json.stored).toBe(1)
    slices = await byMac()
    expect(slices[p.mac]).toMatchObject({ seq: 11, box: "ELEVEN" })
  })

  it("ignores another owner's phone and refuses another owner's Mac", async () => {
    fakeApns()
    const p = await person("wp-cross")
    const q = await person("wp-cross-other")
    const r = await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "MINE", sig: SIG }, [q.phone]: { box: "THEIRS", sig: SIG } })
    expect(r.status).toBe(200)
    expect(r.json).toEqual({ stored: 1, pushed: 1, widgetPhones: 1 })
    expect(sent.map((s) => s.url)).toEqual([`https://api.sandbox.push.apple.com/3/device/${p.wtoken}`])
    expect((await read(q.phone, q.rk.key)).json).toEqual({ slices: [] })
    const theirMac = await snapshot(p.tok, q.mac, 2, { [p.phone]: { box: "X", sig: SIG } })
    expect(theirMac.status).toBe(403)
    expect(theirMac.json.error.code).toBe("not_owner")
    expect((await snapshot(p.tok, p.phone, 2, { [p.phone]: { box: "X", sig: SIG } })).status).toBe(403)
  })

  it("refuses more than 8 boxes, an oversized box and a bad sig or seq", async () => {
    fakeApns()
    const p = await person("wp-bounds")
    const nine = Object.fromEntries(Array.from({ length: 9 }, () => [crypto.randomUUID(), { box: "AAAA", sig: SIG }]))
    const many = await snapshot(p.tok, p.mac, 1, nine)
    expect(many.status).toBe(400)
    expect(many.json.error.message).toContain("at most 8")
    expect((await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "A".repeat(49153), sig: SIG } })).status).toBe(400)
    expect((await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "A".repeat(49152), sig: SIG } })).status).toBe(200)
    expect((await snapshot(p.tok, p.mac, 2, { [p.phone]: { box: "not base64url!", sig: SIG } })).status).toBe(400)
    expect((await snapshot(p.tok, p.mac, 2, { [p.phone]: { box: "AAAA", sig: "ab" } })).status).toBe(400)
    expect((await snapshot(p.tok, p.mac, -1, { [p.phone]: { box: "AAAA", sig: SIG } })).status).toBe(400)
    expect((await snapshot(p.tok, p.mac, 1.5, { [p.phone]: { box: "AAAA", sig: SIG } })).status).toBe(400)
    expect((await snapshot(p.tok, p.mac, 2, {})).status).toBe(400)
  })

  it("sends a WidgetKit push: push type, topic, priority and payload exactly", async () => {
    fakeApns()
    const now = Date.now()
    const clock = vi.spyOn(Date, "now").mockReturnValue(now)
    const p = await person("wp-headers")
    const prod = await person("wp-headers-prod", "production")
    const r = await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "AAAA", sig: SIG } })
    expect(r.json).toEqual({ stored: 1, pushed: 1, widgetPhones: 1 })
    expect(sent).toHaveLength(1)
    expect(sent[0]!.url).toBe(`https://api.sandbox.push.apple.com/3/device/${p.wtoken}`)
    expect(sent[0]!.headers).toMatchObject({
      "apns-push-type": "widgets",
      "apns-topic": "dev.cmux.mobile.push-type.widgets",
      "apns-priority": "5",
      "content-type": "application/json"
    })
    expect(sent[0]!.headers.authorization).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/)
    expect(sent[0]!.body).toBe('{"aps":{"content-changed":true}}')
    expect(JSON.parse(sent[0]!.body)).toEqual({ aps: { "content-changed": true } })

    clock.mockReturnValue(now + 5_000)
    expect((await snapshot(prod.tok, prod.mac, 1, { [prod.phone]: { box: "AAAA", sig: SIG } }, true)).json.pushed).toBe(1)
    expect(sent[1]!.url).toBe(`https://api.push.apple.com/3/device/${prod.wtoken}`)
    expect(sent[1]!.headers["apns-priority"]).toBe("10")
    expect(sent[1]!.headers["apns-topic"]).toBe("dev.cmux.mobile.push-type.widgets")
  })

  it("pushes a phone at most every 15 s, or 4 s when urgent", async () => {
    fakeApns()
    const t0 = Date.now()
    const clock = vi.spyOn(Date, "now").mockReturnValue(t0)
    const p = await person("wp-floor")
    let seq = 0
    const at = async (ms: number, urgent = false) => {
      clock.mockReturnValue(t0 + ms)
      const r = await snapshot(p.tok, p.mac, ++seq, { [p.phone]: { box: "AAAA", sig: SIG } }, urgent)
      expect(r.json.stored).toBe(1)
      return r.json.pushed
    }
    expect(await at(0)).toBe(1)
    expect(await at(10_000)).toBe(0) // 10 s after a push: under the 15 s floor
    expect(await at(10_000, true)).toBe(1) // urgent: 10 s is past the 4 s floor
    expect(await at(12_000, true)).toBe(0) // 2 s after the urgent push
    expect(await at(24_000)).toBe(0) // 14 s after the last push
    expect(await at(25_000)).toBe(1) // 15 s after it
    expect(sent).toHaveLength(3)
  })

  it("forgets a token APNs answers 410 for, and keeps one refused for the key", async () => {
    fakeApns()
    const p = await person("wp-410")
    apnsAnswer = () => new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 })
    const r = await snapshot(p.tok, p.mac, 1, { [p.phone]: { box: "AAAA", sig: SIG } })
    expect(r.json).toEqual({ stored: 1, pushed: 0, widgetPhones: 0 })
    expect((await read(p.phone, p.rk.key)).status).toBe(404)

    const q = await person("wp-403")
    apnsAnswer = () => new Response(JSON.stringify({ reason: "TopicDisallowed" }), { status: 403 })
    expect((await snapshot(q.tok, q.mac, 1, { [q.phone]: { box: "AAAA", sig: SIG } })).json).toEqual({ stored: 1, pushed: 0, widgetPhones: 1 })
    expect((await read(q.phone, q.rk.key)).status).toBe(200)

    const b = await person("wp-baddevice")
    apnsAnswer = () => new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 })
    expect((await snapshot(b.tok, b.mac, 1, { [b.phone]: { box: "AAAA", sig: SIG } })).json.widgetPhones).toBe(0)
    expect((await read(b.phone, b.rk.key)).status).toBe(404)
  })

  it("stores slices but sends nothing without APNs keys", async () => {
    const p = await person("wp-nokeys")
    const noKeys = { ...(env as object), WIDGET_PUSH: "on" }
    const r = await call("PUT", `/v1/devices/${p.mac}/widget-snapshot`, { tok: p.tok, env: noKeys, body: { seq: 1, sealed: { [p.phone]: { box: "AAAA", sig: SIG } } } })
    expect(r.json).toEqual({ stored: 1, pushed: 0, widgetPhones: 1 })
  })
})

describe("GET /v1/widget-snapshot/:deviceId", () => {
  it("answers the right read key, refuses a wrong or missing one, and drops slices after 24 h", async () => {
    fakeApns()
    const t0 = Date.now()
    const clock = vi.spyOn(Date, "now").mockReturnValue(t0)
    const p = await person("wp-read")
    await snapshot(p.tok, p.mac, 7, { [p.phone]: { box: "SEVEN", sig: SIG } })
    const ok = await read(p.phone, p.rk.key)
    expect(ok.status).toBe(200)
    expect(ok.json).toEqual({ slices: [{ mac: p.mac, seq: 7, box: "SEVEN", sig: SIG, storedAt: new Date(t0).toISOString() }] })

    const wrong = await read(p.phone, (await readKey()).key)
    expect(wrong.status).toBe(401)
    expect(wrong.json.error.code).toBe("unauthorized")
    expect((await read(p.phone)).status).toBe(401)
    expect((await read(p.phone, "too-short")).status).toBe(401)
    // A Stack bearer is no read key.
    expect((await call("GET", `/v1/widget-snapshot/${p.phone}`, { tok: p.tok })).status).toBe(401)
    expect((await read(crypto.randomUUID(), p.rk.key)).status).toBe(404)

    clock.mockReturnValue(t0 + 24 * 3600_000 - 1)
    expect((await read(p.phone, p.rk.key)).json.slices).toHaveLength(1)
    clock.mockReturnValue(t0 + 24 * 3600_000 + 1)
    expect((await read(p.phone, p.rk.key)).json).toEqual({ slices: [] })
  })
})

describe("widget push on a database without 0007_mobile_widget_push", () => {
  /** Every table but the widget ones answers no rows; the widget tables do not exist. */
  const conn: MysqlConn = {
    async query(sql) {
      if (/mobile_widget_/.test(sql)) throw Object.assign(new Error("Table 'mobile_widget_tokens' doesn't exist"), { errno: 1146, code: "ER_NO_SUCH_TABLE" })
      return [[], []]
    },
    async end() {}
  }

  it("503s the widget routes only, and the flag-off path never reads the tables", async () => {
    resetSchemaProbe()
    resetWidgetSchemaLog()
    const on = { ...apnsEnv, TEST_MYSQL_CONN: conn }
    const off = { ...(env as object), TEST_MYSQL_CONN: conn }
    const { key } = await readKey()
    const r = await call("GET", `/v1/widget-snapshot/${crypto.randomUUID()}`, { env: on, auth: `Widget ${key}` })
    expect(r.status).toBe(503)
    expect(r.json.error.code).toBe("store.schema_outdated")
    expect(r.json.error.message).toContain("0007_mobile_widget_push")
    expect((await call("GET", `/v1/widget-snapshot/${crypto.randomUUID()}`, { env: off, auth: `Widget ${key}` })).status).toBe(404)
    const tok = await token("wp-schema")
    expect((await call("GET", "/v1/me/devices", { tok, env: on })).status).toBe(200)
    expect((await call("GET", "/v1/me/devices", { tok, env: off })).status).toBe(200)
  })
})

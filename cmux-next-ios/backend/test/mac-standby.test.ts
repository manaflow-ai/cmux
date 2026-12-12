import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { GONE_MS, userHubName, type TeamHub } from "../src/team-hub.ts"
import { standbyMessage, wakeMessage } from "../src/standby.ts"
import { call, connect, register, sockOf, token, worker } from "./helpers.ts"

// Starting cmux from a phone (PROTOCOL.md "Starting cmux from a phone", mac-standby-v1): a Mac registers a standby
// key; its helper holds a standby socket signed with that key while cmux is closed; a phone's signed wake is routed
// to that socket and the helper's answer comes back. The service never checks the phone's signature.

const hex = (b: ArrayBuffer | Uint8Array) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("")

const standbyKey = async () => {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair
  const publicKey = hex((await crypto.subtle.exportKey("raw", pair.publicKey)) as ArrayBuffer)
  const sign = async (bytes: Uint8Array) => hex(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pair.privateKey, bytes))
  return { publicKey, sign }
}
type Key = Awaited<ReturnType<typeof standbyKey>>

/** Opens the standby socket for `mac` signed by `key` (space "" unless given); answers the raw Response when refused. */
const openStandby = async (key: Key, mac: string, opts: { issuedAtMs?: number; space?: string; signature?: string } = {}) => {
  const issuedAtMs = opts.issuedAtMs ?? Date.now()
  const signature = opts.signature ?? (await key.sign(standbyMessage(mac, opts.space ?? "", issuedAtMs)))
  const headers: Record<string, string> = { Upgrade: "websocket", "x-cmux-standby": `v1 ${issuedAtMs} ${signature}` }
  if (opts.space) headers["x-cmux-build-space"] = opts.space
  const res = await worker.fetch(`https://api.test/v1/standby?deviceId=${mac}`, { headers })
  return { res, sock: res.status === 101 ? sockOf(res.webSocket!) : undefined, issuedAtMs }
}

const setup = async (owner: string) => {
  const team = `personal-${owner}`
  const t = await token(owner)
  const mac = await register(t, "mac", team, `${owner} Mac`)
  const phone = await register(t, "phone", team, `${owner} phone`)
  const key = await standbyKey()
  return { team, t, mac, phone, key }
}

const putKey = (t: string, mac: string, publicKey: string) => call("PUT", `/v1/devices/${mac}/standby`, t, { publicKey })

const wakeBody = (phone: string) => ({ phoneDeviceId: phone, issuedAtMs: Date.now(), nonce: "0123456789abcdef0123456789abcdef", signature: "ab".repeat(64) })

const myMac = async (t: string, mac: string) => (await call("GET", "/v1/me/macs", t)).json.macs.find((m: any) => m.deviceId === mac)

describe("Starting cmux from a phone (mac-standby-v1)", () => {
  it("advertises the capability", async () => {
    const r = await call("GET", "/v1/health", undefined)
    expect(r.json.capabilities).toContain("mac-standby-v1")
  })

  it("keeps a standby key only for the caller's own Mac", async () => {
    const { t, mac, phone, key } = await setup("sb-key")
    const ok = await putKey(t, mac, key.publicKey)
    expect(ok.status).toBe(200)
    expect(ok.json.standby).toMatchObject({ deviceId: mac })
    expect(ok.json.standby.keyFingerprint).toMatch(/^[0-9a-f]{16}$/)
    expect((await putKey(t, phone, key.publicKey)).status).toBe(403)
    expect((await putKey(await token("sb-key-other"), mac, key.publicKey)).status).toBe(403)
    expect((await putKey(t, crypto.randomUUID(), key.publicKey)).status).toBe(404)
    expect((await putKey(t, mac, "04" + "00".repeat(64))).status).toBe(400)
    expect((await putKey(t, mac, "not hex")).status).toBe(400)
    expect((await call("DELETE", `/v1/devices/${mac}/standby`, t)).json).toEqual({ deleted: true })
  })

  it("accepts the standby socket with the Mac's key, lists the Mac in standby, and drops it when the socket closes", async () => {
    const { team, t, mac, phone, key } = await setup("sb-open")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(p.frames[0].macs.find((m: any) => m.deviceId === mac)).not.toHaveProperty("standby")
    expect(await myMac(t, mac)).not.toHaveProperty("standby")

    const { res, sock } = await openStandby(key, mac)
    expect(res.status).toBe(101)
    await sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    expect(sock!.frames[0]).toEqual({ type: "standby_hello", deviceId: mac })
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.standby === true))
    // In standby, not online: no hostd runs.
    expect(p.frames.find((f) => f.type === "presence" && f.mac.standby)!.mac.online).toBe(false)
    expect(await myMac(t, mac)).toMatchObject({ online: false, standby: true })
    expect((await call("GET", `/v1/teams/${team}/macs`, t)).json.macs.find((m: any) => m.deviceId === mac)).toMatchObject({ standby: true })
    const boot = (await call("POST", "/v1/me/bootstrap", t, { teamId: team, devices: [] })).json
    expect(boot.myMacs.macs.find((m: any) => m.deviceId === mac)).toMatchObject({ standby: true })
    const p2 = await connect(t, team, await register(t, "phone", team))
    await p2.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(p2.frames[0].macs.find((m: any) => m.deviceId === mac)).toMatchObject({ standby: true })

    sock!.ws.close(1000, "done")
    const before = p.frames.length
    await p.until((s) => s.frames.slice(before).some((f) => f.type === "presence" && f.mac.deviceId === mac && !f.mac.standby))
    expect(await myMac(t, mac)).not.toHaveProperty("standby")
    p.ws.close()
    p2.ws.close()
  })

  it("refuses a standby socket that is unsigned, mis-signed, stale, replayed, keyless or for an unknown Mac, all alike", async () => {
    const { t, mac, key } = await setup("sb-refuse")
    // No key registered yet.
    const keyless = await openStandby(key, mac)
    expect(keyless.res.status).toBe(401)
    expect(await keyless.res.json()).toEqual({ error: { code: "standby.refused", message: "standby refused" } })
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const other = await standbyKey()
    expect((await openStandby(other, mac)).res.status).toBe(401)
    expect((await openStandby(key, mac, { issuedAtMs: Date.now() - 200_000 })).res.status).toBe(401)
    expect((await openStandby(key, mac, { issuedAtMs: Date.now() + 200_000 })).res.status).toBe(401)
    expect((await openStandby(key, crypto.randomUUID())).res.status).toBe(401)
    const noHeader = await worker.fetch(`https://api.test/v1/standby?deviceId=${mac}`, { headers: { Upgrade: "websocket" } })
    expect(noHeader.status).toBe(401)
    // A good one, then the same signed header again: a replay.
    const first = await openStandby(key, mac)
    expect(first.res.status).toBe(101)
    const again = await openStandby(key, mac, { issuedAtMs: first.issuedAtMs })
    expect(again.res.status).toBe(401)
    first.sock!.ws.close()
  })

  it("never lets a Stack token stand in for the standby key", async () => {
    const { t, mac, key } = await setup("sb-token")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const res = await worker.fetch(`https://api.test/v1/standby?deviceId=${mac}`, { headers: { Upgrade: "websocket", authorization: `Bearer ${t}` } })
    expect(res.status).toBe(401)
  })

  it("keeps build spaces apart: a dev space's Mac is unknown to a stable standby socket", async () => {
    const owner = "sb-space"
    const space = "dev:sb-space"
    const t = await token(owner)
    const mac = crypto.randomUUID()
    const reg = await worker.fetch("https://api.test/v1/devices", {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${t}`, "x-cmux-build-space": space },
      body: JSON.stringify({ deviceId: mac, kind: "mac", name: "Dev Mac", teamId: `personal-${owner}` })
    })
    expect(reg.status).toBe(200)
    const key = await standbyKey()
    const put = await worker.fetch(`https://api.test/v1/devices/${mac}/standby`, {
      method: "PUT",
      headers: { "content-type": "application/json", authorization: `Bearer ${t}`, "x-cmux-build-space": space },
      body: JSON.stringify({ publicKey: key.publicKey })
    })
    expect(put.status).toBe(200)
    // Signed for the dev space but sent without it, or signed for stable: refused.
    expect((await openStandby(key, mac, { signature: await key.sign(standbyMessage(mac, space, Date.now())) })).res.status).toBe(401)
    const inSpace = await openStandby(key, mac, { space })
    expect(inSpace.res.status).toBe(101)
    inSpace.sock!.ws.close()
  })

  it("routes a phone's wake to the standby socket and returns the helper's answer", async () => {
    const { t, mac, phone, key } = await setup("sb-wake")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const { sock } = await openStandby(key, mac)
    await sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    const body = wakeBody(phone)
    const pending = call("POST", `/v1/devices/${mac}/wake`, t, body)
    await sock!.until((s) => s.frames.some((f) => f.type === "wake"))
    const wake = sock!.frames.find((f) => f.type === "wake")!
    expect(wake.id).toMatch(/^[0-9a-f-]{36}$/)
    expect(wake.request).toEqual(body)
    sock!.send({ type: "wake_result", id: wake.id, result: "starting" })
    expect(await pending).toEqual({ status: 200, json: { result: "starting" } })

    // A refusal's reason word comes back; anything else from the helper is dropped.
    const second = call("POST", `/v1/devices/${mac}/wake`, t, wakeBody(phone))
    await sock!.until((s) => s.frames.filter((f) => f.type === "wake").length === 2)
    const id2 = sock!.frames.filter((f) => f.type === "wake")[1]!.id
    sock!.send({ type: "wake_result", id: id2, result: "refused", reason: "bad_signature" })
    expect((await second).json).toEqual({ result: "refused", reason: "bad_signature" })
    const third = call("POST", `/v1/devices/${mac}/wake`, t, wakeBody(phone))
    await sock!.until((s) => s.frames.filter((f) => f.type === "wake").length === 3)
    const id3 = sock!.frames.filter((f) => f.type === "wake")[2]!.id
    sock!.send({ type: "wake_result", id: id3, result: "refused", reason: "Some <b>text</b>" })
    expect((await third).json).toEqual({ result: "refused" })
    sock!.ws.close()
  })

  it("answers sent when the helper does not answer in time", async () => {
    const { t, mac, phone, key } = await setup("sb-sent")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const { sock } = await openStandby(key, mac)
    await sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    const r = await call("POST", `/v1/devices/${mac}/wake`, t, wakeBody(phone))
    expect(r).toEqual({ status: 200, json: { result: "sent" } })
    sock!.ws.close()
  })

  it("refuses a wake with no standby socket, for another user's Mac, or with a bad body", async () => {
    const { t, mac, phone } = await setup("sb-nowake")
    const none = await call("POST", `/v1/devices/${mac}/wake`, t, wakeBody(phone))
    expect(none.status).toBe(409)
    expect(none.json.error.code).toBe("standby.unavailable")
    expect((await call("POST", `/v1/devices/${mac}/wake`, await token("sb-nowake-other"), wakeBody(phone))).status).toBe(403)
    expect((await call("POST", `/v1/devices/${crypto.randomUUID()}/wake`, t, wakeBody(phone))).status).toBe(404)
    for (const bad of [{ ...wakeBody(phone), phoneDeviceId: "x" }, { ...wakeBody(phone), nonce: "short" }, { ...wakeBody(phone), signature: "zz" }, { ...wakeBody(phone), issuedAtMs: "now" }])
      expect((await call("POST", `/v1/devices/${mac}/wake`, t, bad)).status).toBe(400)
  })

  it("keeps the standby socket out of signaling: it cannot signal, and a phone cannot dial it", async () => {
    const { team, t, mac, phone, key } = await setup("sb-apart")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const { sock } = await openStandby(key, mac)
    await sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    sock!.send({ type: "signal", to: phone, sessionId: crypto.randomUUID(), payload: { kind: "wg-init" } })
    await sock!.until((s) => s.frames.some((f) => f.type === "error"))
    expect(sock!.frames.find((f) => f.type === "error")!.code).toBe("bad_request")
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    const sessionId = crypto.randomUUID()
    p.send({ type: "signal", to: mac, sessionId, payload: { kind: "wg-init" } })
    await p.until((s) => s.frames.some((f) => f.type === "error" && f.sessionId === sessionId))
    expect(p.frames.find((f) => f.type === "error" && f.sessionId === sessionId)!.code).toBe("offline")
    expect(sock!.frames.some((f) => f.type === "signal")).toBe(false)
    // The Mac's own signaling socket and its standby socket live side by side.
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(sock!.closed).toBe(false)
    expect(await myMac(t, mac)).toMatchObject({ online: true, standby: true })
    for (const s of [sock!, p, m]) s.ws.close()
  })

  it("closes the old socket when a new key is registered, and forgets the key with the standby, the device or the account", async () => {
    const { t, mac, key } = await setup("sb-forget")
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const a = await openStandby(key, mac)
    await a.sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    const next = await standbyKey()
    expect((await putKey(t, mac, next.publicKey)).status).toBe(200)
    await a.sock!.until((s) => s.closed)
    expect(a.sock!.closeCode).toBe(4000)
    expect((await openStandby(key, mac)).res.status).toBe(401)

    const b = await openStandby(next, mac)
    await b.sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    expect((await call("DELETE", `/v1/devices/${mac}/standby`, t)).status).toBe(200)
    await b.sock!.until((s) => s.closed)
    expect(b.sock!.closeCode).toBe(4002)
    expect((await openStandby(next, mac)).res.status).toBe(401)

    expect((await putKey(t, mac, next.publicKey)).status).toBe(200)
    const c = await openStandby(next, mac)
    await c.sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    expect((await call("DELETE", `/v1/devices/${mac}`, t)).status).toBe(200)
    await c.sock!.until((s) => s.closed)
    expect((await openStandby(next, mac)).res.status).toBe(401)
  })

  it("closes a standby socket the hub has not heard for GONE_MS", async () => {
    const owner = "sb-silent"
    const { t, mac, key } = await setup(owner)
    expect((await putKey(t, mac, key.publicKey)).status).toBe(200)
    const { sock } = await openStandby(key, mac)
    await sock!.until((s) => s.frames.some((f) => f.type === "standby_hello"))
    const ns = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
    const hub = ns.get(ns.idFromName(userHubName(owner)))
    await runInDurableObject(hub, (h, state) => {
      for (const ws of state.getWebSockets(`standby:${mac}`)) {
        const any = h as unknown as { attach(ws: WebSocket): Record<string, unknown>; attachments: WeakMap<WebSocket, unknown> }
        const att = { ...any.attach(ws), connectedAt: Date.now() - GONE_MS - 1000 }
        ws.serializeAttachment(att)
        any.attachments.set(ws, att)
      }
    })
    await runDurableObjectAlarm(hub)
    await sock!.until((s) => s.closed)
    expect(sock!.closeCode).toBe(4005)
    expect(await myMac(t, mac)).not.toHaveProperty("standby")
  })

  it("signs exactly the documented bytes", () => {
    const d = new TextDecoder()
    expect(d.decode(standbyMessage("m", "dev:x", 5))).toBe("cmux-mobile standby v1\nm\ndev:x\n5")
    expect(d.decode(standbyMessage("m", "", 5))).toBe("cmux-mobile standby v1\nm\n\n5")
    expect(d.decode(wakeMessage("m", "p", 5, "n"))).toBe("cmux-mobile wake v1\nm\np\n5\nn")
  })
})


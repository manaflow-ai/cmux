import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { FREE_MAILBOX_LIMITS, mailboxLimits } from "../src/mailbox-limits.ts"
import type { TeamHub } from "../src/team-hub.ts"
import { call, connect, register, token } from "./helpers.ts"

// PROTOCOL.md "Store and forward": Stop takes a held item back (withdraw), and the per-plan limits.

const SIG = "ab".repeat(64)
const sealedBox = (n = 200) => "x".repeat(n)
const HOUR = 3_600_000
const post = (t: string, mac: string, body: Record<string, unknown>) => call("POST", `/v1/devices/${mac}/mailbox`, t, body)
const withdraw = (t: string, mac: string, id: string, from: string) => call("DELETE", `/v1/devices/${mac}/mailbox/${id}?from=${from}`, t)
const state = async (t: string, mac: string, id: string) => (await call("GET", `/v1/devices/${mac}/mailbox/${id}`, t)).json
const wait = (ms: number) => new Promise((r) => setTimeout(r, ms))
const hubOf = (user: string) => {
  const ns = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
  return ns.get(ns.idFromName(`user:${user}`))
}

describe("withdraw a held item", () => {
  it("before delivery: the item is withdrawn, a repeat says the same, and the Mac never gets it", async () => {
    const t = await token("wd-before")
    const mac = await register(t, "mac", "personal-wd-before")
    const phone = await register(t, "phone", "personal-wd-before")
    const gone = crypto.randomUUID()
    const kept = crypto.randomUUID()
    await post(t, mac, { id: gone, from: phone, sealed: sealedBox(), hold: 3600 })
    await post(t, mac, { id: kept, from: phone, sealed: sealedBox(), hold: 3600 })
    expect(await withdraw(t, mac, gone, phone)).toEqual({ status: 200, json: { state: "withdrawn" } })
    expect(await withdraw(t, mac, gone, phone)).toEqual({ status: 200, json: { state: "withdrawn" } })
    expect(await state(t, mac, gone)).toEqual({ state: "withdrawn", seq: 1, expiresAt: expect.any(Number) })
    const s = await connect(t, "personal-wd-before", mac)
    await s.until((x) => x.frames.some((f) => f.type === "mailbox"))
    await wait(100)
    const sent = s.frames.filter((f) => f.type === "mailbox").flatMap((f) => f.items as Array<{ id: string; seq: number }>)
    // Only the later item goes; its seq leaves the gap the Mac already allows.
    expect(sent.map((i) => [i.id, i.seq])).toEqual([[kept, 2]])
    s.ws.close()
  })

  it("after delivery: the Mac took it, so the answer is already_delivered, before and after its ack", async () => {
    const t = await token("wd-after")
    const mac = await register(t, "mac", "personal-wd-after")
    const phone = await register(t, "phone", "personal-wd-after")
    const s = await connect(t, "personal-wd-after", mac)
    await s.until((x) => x.frames.some((f) => f.type === "hello"))
    const id = crypto.randomUUID()
    expect((await post(t, mac, { id, from: phone, sealed: sealedBox(), hold: 3600 })).json).toMatchObject({ delivered: true })
    const r = await withdraw(t, mac, id, phone)
    expect(r.status).toBe(409)
    expect(r.json.error.code).toBe("already_delivered")
    s.send({ type: "mailbox_ack", results: [{ id, applied: true, sig: SIG }] })
    for (let i = 0; i < 40 && (await state(t, mac, id)).state === "queued"; i++) await wait(25)
    expect((await withdraw(t, mac, id, phone)).json.error.code).toBe("already_delivered")
    expect(await state(t, mac, id)).toMatchObject({ state: "applied", sig: SIG })
    s.ws.close()
  })

  it("only the sending phone withdraws, only a known item, and only with a phone id", async () => {
    const t = await token("wd-who")
    const mac = await register(t, "mac", "personal-wd-who")
    const phone = await register(t, "phone", "personal-wd-who")
    const other = await register(t, "phone", "personal-wd-who")
    const id = crypto.randomUUID()
    await post(t, mac, { id, from: phone, sealed: sealedBox(), hold: 3600 })
    expect((await withdraw(t, mac, id, other)).status).toBe(403)
    expect((await withdraw(t, mac, id, mac)).status).toBe(403)
    expect((await withdraw(t, mac, crypto.randomUUID(), phone)).status).toBe(404)
    expect((await call("DELETE", `/v1/devices/${mac}/mailbox/${id}`, t)).status).toBe(400)
    const stranger = await token("wd-stranger")
    expect((await withdraw(stranger, mac, id, phone)).status).toBe(403)
    expect(await state(t, mac, id)).toMatchObject({ state: "queued" })
  })
})

describe("limits per plan", () => {
  it("reads the env table by plan, keeps the free limits otherwise, and never holds past 24 hours", () => {
    expect(mailboxLimits(undefined)).toEqual(FREE_MAILBOX_LIMITS)
    expect(mailboxLimits("not json")).toEqual(FREE_MAILBOX_LIMITS)
    expect(mailboxLimits(JSON.stringify({ team: { holdItems: 9 } }))).toEqual(FREE_MAILBOX_LIMITS)
    const table = JSON.stringify({ free: { perDay: 50, holdItems: -1 }, team: { holdMaxSec: 999_999, holdItems: 256, holdBytes: "big" } })
    expect(mailboxLimits(table)).toEqual({ ...FREE_MAILBOX_LIMITS, perDay: 50 })
    expect(mailboxLimits(table, "team")).toEqual({ ...FREE_MAILBOX_LIMITS, holdMaxMs: 86_400_000, holdItems: 256 })
  })

  it("refuses a held post past the plan's count, bytes or posts a day; short replies keep their own bound", async () => {
    const t = await token("wd-limit")
    const mac = await register(t, "mac", "personal-wd-limit")
    const phone = await register(t, "phone", "personal-wd-limit")
    const hub = hubOf("wd-limit")
    const item = (sealed = sealedBox()) => ({ id: crypto.randomUUID(), mac, from: phone, sealed })
    const small = { ...FREE_MAILBOX_LIMITS, holdItems: 2, holdBytes: 450, perDay: 3 }
    expect(await hub.mailboxPost("wd-limit", item(), HOUR, small)).toMatchObject({ queued: true })
    expect(await hub.mailboxPost("wd-limit", item(), HOUR, small)).toMatchObject({ queued: true })
    expect(await hub.mailboxPost("wd-limit", item(), HOUR, small)).toEqual({ error: "full" })
    expect(await hub.mailboxPost("wd-limit", item(), HOUR, { ...small, holdItems: 9 })).toEqual({ error: "full" })
    expect(await hub.mailboxPost("wd-limit", item("x".repeat(10)), HOUR, { ...small, holdItems: 9 })).toMatchObject({ queued: true })
    // Three held posts today: the fourth is refused even with room in the queue.
    expect(await hub.mailboxPost("wd-limit", item("x"), HOUR, { ...small, holdItems: 9, holdBytes: 9_999 })).toEqual({ error: "daily" })
    expect(await hub.mailboxPost("wd-limit", item(), 60_000, small)).toMatchObject({ queued: true })
  })
})

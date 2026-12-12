import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { MAX_OFFLINE_GRACE_MS, OFFLINE_GRACE_MS, userHubName, type TeamHub } from "../src/team-hub.ts"
import { call, connect, register, token } from "./helpers.ts"

// A Mac whose signaling socket closed without a word is not announced offline for `OFFLINE_GRACE_MS`: it nearly
// always has a new socket within seconds (measured: half of 1,780 reconnects under 1.8 s, 95% under 8 s), and the
// link beside signaling never noticed. 2026-12-10 07:43:54Z and 07:45:02Z: two such resets, 1.0 s and 2.6 s long,
// each announced at once, and the phone said "Reconnecting" on a link that had not failed.

const hubs = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
const hubOf = (owner: string) => hubs.get(hubs.idFromName(userHubName(owner)))
const presences = (frames: Array<any>, mac: string) => frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).map((f) => f.mac)
const due = (owner: string, mac: string) =>
  runInDurableObject(hubOf(owner), (_h, state) => (state.storage.sql.exec(`SELECT offline_due FROM macs WHERE device_id = ?`, mac).toArray()[0]?.offline_due as number | null) ?? null)
/** Moves the held word's deadline into the past, as if the grace had run out, and runs the hub's alarm. */
const expire = async (owner: string, mac: string) => {
  await runInDurableObject(hubOf(owner), (_h, state) => void state.storage.sql.exec(`UPDATE macs SET offline_due = 1 WHERE device_id = ?`, mac))
  await runDurableObjectAlarm(hubOf(owner))
}
const listed = async (tok: string, team: string, mac: string) => [
  (await call("GET", `/v1/teams/${team}/macs`, tok)).json.macs.find((m: any) => m.deviceId === mac),
  (await call("GET", "/v1/me/macs", tok)).json.macs.find((m: any) => m.deviceId === mac)
]

const setup = async (owner: string, grace: number | undefined = OFFLINE_GRACE_MS) => {
  const team = `personal-${owner}`
  const t = await token(owner)
  const mac = await register(t, "mac", team, "Studio")
  const phone = await register(t, "phone", team)
  const m = await connect(t, team, mac)
  await m.until((s) => s.frames.some((f) => f.type === "hello"))
  const p = await connect(t, team, phone)
  await p.until((s) => s.frames.some((f) => f.type === "hello"))
  await hubOf(owner).setOfflineGraceForTest(grace)
  return { team, t, mac, phone, m, p }
}

describe("Offline grace", () => {
  it("defaults to 8 s and is bounded", () => {
    expect(OFFLINE_GRACE_MS).toBe(8_000)
    expect(MAX_OFFLINE_GRACE_MS).toBe(30_000)
  })

  it("a Mac that reconnects within the grace is never announced offline", async () => {
    const owner = "grace-reconnect"
    const { team, t, mac, m, p } = await setup(owner)
    const seen = p.frames.length
    m.ws.close(3000, "reset")
    // The hub holds the word: a deadline is recorded, nothing is sent, and every listing still says online.
    await expect.poll(() => due(owner, mac)).not.toBeNull()
    expect(presences(p.frames.slice(seen), mac)).toEqual([])
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: true })
    // A phone that connects meanwhile hears the same in its hello.
    const p2 = await connect(t, team, await register(t, "phone", team))
    await p2.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(p2.frames[0].macs.find((x: any) => x.deviceId === mac)).toMatchObject({ online: true })

    // The Mac is back (1 to 3 s later in the field).
    const back = await connect(t, team, mac)
    await back.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(await due(owner, mac)).toBeNull()
    // The alarm the close armed finds nothing to say.
    await runDurableObjectAlarm(hubOf(owner))
    const after = presences(p.frames.slice(seen), mac)
    expect(after.every((x) => x.online === true)).toBe(true)
    expect(after.some((x) => x.online === false)).toBe(false)
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: true })
  })

  it("a Mac that stays away is announced offline once the grace runs out, with when it was last seen", async () => {
    const owner = "grace-gone"
    const { team, t, mac, m, p } = await setup(owner)
    const before = Date.now()
    m.ws.close(3000, "reset")
    await expect.poll(() => due(owner, mac)).not.toBeNull()
    const deadline = (await due(owner, mac))!
    expect(deadline - before).toBeGreaterThanOrEqual(OFFLINE_GRACE_MS - 1000)
    expect(deadline - before).toBeLessThanOrEqual(OFFLINE_GRACE_MS + 5000)
    // An alarm that comes early says nothing.
    await runDurableObjectAlarm(hubOf(owner))
    expect(presences(p.frames, mac).some((x) => x.online === false)).toBe(false)

    await expire(owner, mac)
    await p.until((s) => presences(s.frames, mac).some((x) => x.online === false))
    const off = presences(p.frames, mac).at(-1)
    expect(off.online).toBe(false)
    // Last seen is when its socket closed, not when the hub said so.
    expect(Date.parse(off.lastSeenAt)).toBeLessThan(before + 5000)
    expect(await due(owner, mac)).toBeNull()
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: false })
    // Said once.
    await runDurableObjectAlarm(hubOf(owner))
    expect(presences(p.frames, mac).filter((x) => x.online === false).length).toBe(1)
  })

  it("a Mac that says why it goes is announced at once, grace or not", async () => {
    const owner = "grace-quit"
    const { team, t, mac, m, p } = await setup(owner)
    m.send({ type: "going_offline", reason: "quit" })
    await m.until((s) => s.frames.some((f) => f.type === "offline_noted"))
    m.ws.close(1000, "bye")
    await p.until((s) => presences(s.frames, mac).some((x) => x.online === false))
    expect(presences(p.frames, mac).at(-1)).toMatchObject({ online: false, offlineReason: "quit" })
    expect(await due(owner, mac)).toBeNull()
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: false, offlineReason: "quit" })
  })

  it("with the grace at 0 a closed socket is announced at once, as before", async () => {
    const owner = "grace-off"
    const { mac, m, p } = await setup(owner, 0)
    m.ws.close(3000, "reset")
    await p.until((s) => presences(s.frames, mac).some((x) => x.online === false))
    expect(await due(owner, mac)).toBeNull()
  })

  it("a signal for a Mac inside its grace is still refused as offline: only presence waits", async () => {
    const owner = "grace-signal"
    const { mac, m, p } = await setup(owner)
    m.ws.close(3000, "reset")
    await expect.poll(() => due(owner, mac)).not.toBeNull()
    const sessionId = crypto.randomUUID()
    p.send({ type: "signal", to: mac, sessionId, payload: { kind: "wg-init" } })
    await p.until((s) => s.frames.some((f) => f.type === "error" && f.sessionId === sessionId))
    expect(p.frames.find((f) => f.type === "error" && f.sessionId === sessionId)).toMatchObject({ code: "offline" })
  })
})

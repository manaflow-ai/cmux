import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { GONE_MS, userHubName, type TeamHub } from "../src/team-hub.ts"
import { call, connect, register, token } from "./helpers.ts"

// Why a Mac is offline (PROTOCOL.md "Why a Mac is offline"): before hostd lets go for a known reason (cmux quit, the
// Mac going to sleep, iPhone connections turned off, a sign-out) the Mac says so on its signaling socket, and every Mac
// listing carries it, so the phone says exactly why instead of "Your Macs are offline".

const hubOf = (owner: string) => {
  const ns = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
  return ns.get(ns.idFromName(userHubName(owner)))
}

/** The Mac as every route lists it: the team's Macs, the account's Macs, the bootstrap's two copies and the device list. */
const listed = async (tok: string, team: string, mac: string) => {
  const inTeam = (await call("GET", `/v1/teams/${team}/macs`, tok)).json.macs.find((m: any) => m.deviceId === mac)
  const mine = (await call("GET", "/v1/me/macs", tok)).json.macs.find((m: any) => m.deviceId === mac)
  const boot = (await call("POST", "/v1/me/bootstrap", tok, { teamId: team, devices: [] })).json
  const device = (await call("GET", "/v1/me/devices", tok)).json.devices.find((d: any) => d.deviceId === mac)
  return [inTeam, mine, boot.macs.macs.find((m: any) => m.deviceId === mac), boot.myMacs.macs.find((m: any) => m.deviceId === mac), device]
}

const lastPresence = (frames: Array<any>, mac: string) => frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)?.mac

describe("Why a Mac is offline", () => {
  for (const reason of ["quit", "connections_off", "signed_out"] as const) {
    it(`lists ${reason} for a Mac that said it before its socket closed, everywhere, until it connects again`, async () => {
      const owner = `why-${reason}`
      const team = `personal-${owner}`
      const t = await token(owner)
      const mac = await register(t, "mac", team, "Studio")
      const phone = await register(t, "phone", team)
      const m = await connect(t, team, mac)
      await m.until((s) => s.frames.some((f) => f.type === "hello"))
      const p = await connect(t, team, phone)
      await p.until((s) => s.frames.some((f) => f.type === "hello"))

      // The Mac says why, and the hub answers once it has it (hostd lets go only then).
      const before = Date.now()
      m.send({ type: "going_offline", reason })
      await m.until((s) => s.frames.some((f) => f.type === "offline_noted"))
      expect(m.frames.find((f) => f.type === "offline_noted")).toEqual({ type: "offline_noted", reason })
      // Still online until the close: a reason other than sleep is never listed for an online Mac.
      for (const x of await listed(t, team, mac)) {
        expect(x).toMatchObject({ online: true })
        expect(x).not.toHaveProperty("offlineReason")
      }

      // hostd stops: the phone hears it offline, and why.
      m.ws.close(1000, "bye")
      await p.until((s) => lastPresence(s.frames, mac)?.online === false)
      const off = lastPresence(p.frames, mac)
      expect(off.offlineReason).toBe(reason)
      expect(Date.parse(off.offlineAt)).toBeGreaterThanOrEqual(before - 1000)
      for (const x of await listed(t, team, mac)) {
        expect(x).toMatchObject({ online: false, offlineReason: reason })
        expect(Date.parse(x.offlineAt)).toBeGreaterThanOrEqual(before - 1000)
      }
      // A phone that connects later hears it in its hello.
      const p2 = await connect(t, team, await register(t, "phone", team))
      await p2.until((s) => s.frames.some((f) => f.type === "hello"))
      expect(p2.frames[0].macs.find((x: any) => x.deviceId === mac)).toMatchObject({ online: false, offlineReason: reason })

      // cmux runs again: online, and the reason is gone everywhere.
      const seen = p.frames.length
      const back = await connect(t, team, mac)
      await p.until((s) => s.frames.slice(seen).some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))
      expect(lastPresence(p.frames, mac)).not.toHaveProperty("offlineReason")
      for (const x of await listed(t, team, mac)) {
        expect(x).toMatchObject({ online: true })
        expect(x).not.toHaveProperty("offlineReason")
        expect(x).not.toHaveProperty("offlineAt")
      }
      // And it goes away again without saying: no stale reason from before.
      back.ws.close(1000, "bye")
      await p.until((s) => lastPresence(s.frames, mac)?.online === false && s.frames.length > seen + 1)
      expect(lastPresence(p.frames, mac)).not.toHaveProperty("offlineReason")
      for (const x of await listed(t, team, mac)) expect(x).not.toHaveProperty("offlineReason")
      p.ws.close()
      p2.ws.close()
    })
  }

  it("lists an asleep Mac at once (its socket stays half open), still asleep once the hub retires that socket", async () => {
    const owner = "why-sleep"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "MacBook Pro")
    const phone = await register(t, "phone", team)
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))

    m.send({ type: "going_offline", reason: "sleep" })
    await m.until((s) => s.frames.some((f) => f.type === "offline_noted" && f.reason === "sleep"))
    // Phones hear it now, not after the hub gives up on the socket: online (the socket is open), and asleep.
    await p.until((s) => lastPresence(s.frames, mac)?.offlineReason === "sleep")
    expect(lastPresence(p.frames, mac)).toMatchObject({ online: true, offlineReason: "sleep" })
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: true, offlineReason: "sleep" })

    // The Mac sleeps: past GONE_MS the hub retires the socket; the phone hears it offline, still asleep.
    await runInDurableObject(hubOf(owner), (hub, state) => {
      state.storage.sql.exec(`UPDATE macs SET last_ping_at = ? WHERE device_id = ?`, String(Date.now() - 200_000), mac)
      for (const ws of state.getWebSockets(mac)) {
        const h = hub as unknown as { attach(ws: WebSocket): Record<string, unknown>; setAttach(ws: WebSocket, a: Record<string, unknown>): void }
        h.setAttach(ws, { ...h.attach(ws), connectedAt: Date.now() - GONE_MS - 5_000 })
      }
    })
    expect(await runDurableObjectAlarm(hubOf(owner))).toBe(true)
    await p.until((s) => lastPresence(s.frames, mac)?.online === false)
    expect(lastPresence(p.frames, mac)).toMatchObject({ online: false, offlineReason: "sleep" })
    for (const x of await listed(t, team, mac)) expect(x).toMatchObject({ online: false, offlineReason: "sleep" })

    // It wakes: hostd reconnects (network_changed), and it is awake again.
    const seen = p.frames.length
    const awake = await connect(t, team, mac)
    await p.until((s) => s.frames.slice(seen).some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))
    expect(lastPresence(p.frames, mac)).not.toHaveProperty("offlineReason")
    for (const x of await listed(t, team, mac)) {
      expect(x).toMatchObject({ online: true })
      expect(x).not.toHaveProperty("offlineReason")
    }
    awake.ws.close()
    p.ws.close()
  })

  it("keeps nothing for a word it does not know, and refuses the frame from a phone", async () => {
    const owner = "why-odd"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Mini")
    const phone = await register(t, "phone", team)
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    m.send({ type: "going_offline", reason: "<b>lunch</b>" })
    await m.until((s) => s.frames.some((f) => f.type === "offline_noted"))
    expect(m.frames.find((f) => f.type === "offline_noted")).toEqual({ type: "offline_noted", reason: null })
    m.ws.close(1000, "bye")
    for (const x of await listed(t, team, mac)) {
      expect(x).toMatchObject({ online: false })
      expect(x).not.toHaveProperty("offlineReason")
    }

    // A phone cannot say a Mac went offline.
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    p.send({ type: "going_offline", reason: "quit" })
    await p.until((s) => s.frames.some((f) => f.type === "error"))
    expect(p.frames.find((f) => f.type === "error")).toMatchObject({ code: "bad_request", message: "only a Mac goes offline" })
    for (const x of await listed(t, team, mac)) expect(x).not.toHaveProperty("offlineReason")
    p.ws.close()
  })

  it("never shows one user's Mac reason to another user", async () => {
    const team = "personal-why-ann"
    const ann = await token("why-ann")
    const bob = await token("why-bob")
    const mac = await register(ann, "mac", team, "Ann's Mac")
    const m = await connect(ann, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    m.send({ type: "going_offline", reason: "quit" })
    await m.until((s) => s.frames.some((f) => f.type === "offline_noted"))
    m.ws.close(1000, "bye")
    expect((await call("GET", "/v1/me/macs", ann)).json.macs.find((x: any) => x.deviceId === mac)).toMatchObject({ offlineReason: "quit" })
    expect((await call("GET", "/v1/me/macs", bob)).json.macs.find((x: any) => x.deviceId === mac)).toBeUndefined()
  })
})

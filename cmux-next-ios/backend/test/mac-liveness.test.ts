import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { ALIVE_WITHIN_MS, macVerdict, startVerdict, type IncidentReport } from "../src/connectivity-alerts.ts"
import { FLIP_GRACE_MS, GONE_MS, LAST_PING_AGE_CAP_MS, userHubName, type MacLiveness, type TeamHub } from "../src/team-hub.ts"
import { call, connect, register, token, waitDeadline, type Sock } from "./helpers.ts"

// Mac liveness (PROTOCOL.md "Mac liveness"): the hub's verdict on whether an online Mac is awake, which its listings
// and `presence` frames carry so the phone's connection ledger can excuse a Mac that was asleep. The rule is the
// incident desk's (`macVerdict`); a Mac that sleeps keeps its socket half open, so only its pings say so.

const hubOf = (owner: string) => {
  const ns = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
  return ns.get(ns.idFromName(userHubName(owner)))
}

type Internals = {
  announceFlips(now: number): number | undefined
  macList(team?: string): Array<Record<string, unknown>>
  presence(deviceId: string, now?: number): Record<string, unknown>
  liveness(ws: WebSocket, now: number): { awake: boolean | null; lastPingAgeMs?: number }
}

/** Runs `f` on the hub with its private methods (the runtime's ping time cannot be moved back, so `now` moves forward). */
const inHub = <T>(owner: string, f: (hub: Internals, state: DurableObjectState) => T) =>
  runInDurableObject(hubOf(owner), (hub, state) => f(hub as unknown as Internals, state))

/** The Mac pings (answered by the runtime, which keeps the time) and the hub has seen it. */
const ping = async (mac: Sock, owner: string, deviceId: string) => {
  mac.ws.send("ping")
  const deadline = waitDeadline()
  while (Date.now() < deadline) {
    if ((await inHub(owner, (hub) => hub.presence(deviceId))).awake === true) return
    await new Promise((r) => setTimeout(r, 25))
  }
  throw new Error("the hub never recorded the ping")
}

const listed = async (tok: string, team: string, mac: string) => {
  const inTeam = (await call("GET", `/v1/teams/${team}/macs`, tok)).json.macs.find((m: any) => m.deviceId === mac)
  const mine = (await call("GET", "/v1/me/macs", tok)).json.macs.find((m: any) => m.deviceId === mac)
  const boot = (await call("POST", "/v1/me/bootstrap", tok, { teamId: team, devices: [] })).json
  return [inTeam, mine, boot.macs.macs.find((m: any) => m.deviceId === mac), boot.myMacs.macs.find((m: any) => m.deviceId === mac)]
}

const presenceFrames = (s: Sock, mac: string) => s.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac)

describe("macVerdict (the one rule)", () => {
  const live = (over: Partial<MacLiveness>): MacLiveness => ({ connected: true, lastPingAt: null, pings: true, ...over })
  const T = 1_000_000

  it("flips with the ping's age at ALIVE_WITHIN_MS", () => {
    const since = T - ALIVE_WITHIN_MS
    expect(macVerdict(live({ lastPingAt: T - 15_000 }), since)).toBe("awake")
    expect(macVerdict(live({ lastPingAt: since }), since)).toBe("awake")
    expect(macVerdict(live({ lastPingAt: since - 1 }), since)).toBe("mac_asleep")
    expect(macVerdict(live({ lastPingAt: T - 10 * 60_000 }), since)).toBe("mac_asleep")
  })

  it("says unknown for a host that never pinged, and offline for a Mac that is not connected", () => {
    expect(macVerdict(live({ pings: false }), T)).toBe("mac_liveness_unknown")
    expect(macVerdict(live({ connected: false, lastPingAt: T }), T - 1)).toBe("awake" as never)
    expect(macVerdict(live({ connected: false, lastPingAt: null, pings: true }), T)).toBe("mac_offline")
    expect(macVerdict(null, T)).toBe("mac_offline")
  })

  it("is what the incident desk's startVerdict uses (same answers for the same Mac)", () => {
    const report = {
      kind: "mac_unreachable", state: "open", startedAt: new Date(T - 31_000).toISOString(), observedAt: new Date(T).toISOString(), serviceReachable: true
    } as unknown as IncidentReport
    for (const lastPingAt of [T - 1_000, T - 31_000, T - ALIVE_WITHIN_MS - 1, T - 120_000]) {
      const l = live({ lastPingAt })
      const asked = startVerdict(report, { liveness: l }, T)
      const since = Math.max(T - 31_000, T - ALIVE_WITHIN_MS)
      expect(asked ?? "awake").toBe(macVerdict(l, since))
    }
  })
})

describe("Mac liveness in presence", () => {
  it("is absent for an offline Mac, null before the first ping, and true once it pinged (hello, presence, every route)", async () => {
    const owner = "live-ann"
    const team = `personal-${owner}`
    const t = await token(owner)
    const phone = await register(t, "phone", team)
    const mac = await register(t, "mac", team, "Live Mac")

    // Offline: nothing new on the wire (an old phone sees the same shape as before).
    for (const m of await listed(t, team, mac)) {
      expect(m).toMatchObject({ online: false })
      expect(m).not.toHaveProperty("awake")
      expect(m).not.toHaveProperty("lastPingAgeMs")
    }
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(p.frames[0].macs.find((m: any) => m.deviceId === mac)).not.toHaveProperty("awake")

    // Connected, no ping yet: a connect alone proves nothing (a dark wake), so the verdict is unknown (null).
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    await p.until((s) => presenceFrames(s, mac).some((f) => f.mac.online))
    const first = presenceFrames(p, mac).find((f) => f.mac.online)!.mac
    expect(first.awake).toBeNull()
    expect(first).not.toHaveProperty("lastPingAgeMs")
    for (const x of await listed(t, team, mac)) {
      expect(x).toMatchObject({ online: true, awake: null })
      expect(x).not.toHaveProperty("lastPingAgeMs")
    }

    // It pings: awake, and the age of the ping is the hub's own measure.
    await ping(m, owner, mac)
    for (const x of await listed(t, team, mac)) {
      expect(x).toMatchObject({ online: true, awake: true })
      expect(x.lastPingAgeMs).toBeGreaterThanOrEqual(0)
      expect(x.lastPingAgeMs).toBeLessThan(ALIVE_WITHIN_MS)
    }
    const p2 = await connect(t, team, await register(t, "phone", team))
    await p2.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(p2.frames[0].macs.find((x: any) => x.deviceId === mac)).toMatchObject({ awake: true })

    // The Mac goes away: offline again, nothing new on the wire.
    m.ws.close(1000, "done")
    await p.until((s) => presenceFrames(s, mac).some((f) => !f.mac.online))
    const off = presenceFrames(p, mac).at(-1)!.mac
    expect(off).toMatchObject({ online: false })
    expect(off).not.toHaveProperty("awake")
    expect(off).not.toHaveProperty("lastPingAgeMs")
    p.ws.close()
    p2.ws.close()
  })

  it("flips to asleep when its pings stop, and says so once, without waiting for the socket to close", async () => {
    const owner = "live-bob"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Sleepy Mac")
    const phone = await register(t, "phone", team)
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    await ping(m, owner, mac)
    const before = presenceFrames(p, mac).length

    // Awake: nothing to announce, and the next look is when it could first be asleep.
    const nextLook = await inHub(owner, (hub) => hub.announceFlips(Date.now()))
    expect(presenceFrames(p, mac)).toHaveLength(before)
    expect(nextLook!).toBeGreaterThan(Date.now() + 15_000)
    expect(nextLook!).toBeLessThanOrEqual(Date.now() + ALIVE_WITHIN_MS + FLIP_GRACE_MS)

    // 44 s on: still awake. 60 s on: asleep, and the phone hears it as an ordinary presence frame.
    await inHub(owner, (hub) => hub.announceFlips(Date.now() + ALIVE_WITHIN_MS - 1_000))
    expect(presenceFrames(p, mac)).toHaveLength(before)
    const later = Date.now() + 60_000
    const after = await inHub(owner, (hub) => hub.announceFlips(later))
    expect(after).toBeUndefined()
    await p.until((s) => presenceFrames(s, mac).length === before + 1)
    const asleep = presenceFrames(p, mac).at(-1)!.mac
    expect(asleep).toMatchObject({ deviceId: mac, online: true, awake: false })
    expect(asleep.lastPingAgeMs).toBeGreaterThanOrEqual(59_000)
    expect(asleep.lastPingAgeMs).toBeLessThanOrEqual(61_000)
    // The socket is still open: only its pings stopped.
    expect(m.closed).toBe(false)

    // Said once: looking again, still asleep, sends nothing.
    await inHub(owner, (hub) => hub.announceFlips(later + 5_000))
    await new Promise((r) => setTimeout(r, 100))
    expect(presenceFrames(p, mac)).toHaveLength(before + 1)

    // It wakes on the same socket and pings: the next look that happens tells the phone it is awake again.
    await inHub(owner, (hub) => hub.announceFlips(Date.now()))
    await p.until((s) => presenceFrames(s, mac).length === before + 2)
    expect(presenceFrames(p, mac).at(-1)!.mac).toMatchObject({ awake: true })
    m.ws.close()
    p.ws.close()
  })

  it("caps lastPingAgeMs, and a Mac that never pinged stays null however long it is quiet", async () => {
    const owner = "live-cap"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Quiet Mac")
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    const never = await inHub(owner, (hub, state) => hub.liveness(state.getWebSockets(mac)[0]!, Date.now() + 3_600_000))
    expect(never).toEqual({ awake: null })
    await ping(m, owner, mac)
    const old = await inHub(owner, (hub, state) => hub.liveness(state.getWebSockets(mac)[0]!, Date.now() + 3_600_000))
    expect(old).toEqual({ awake: false, lastPingAgeMs: LAST_PING_AGE_CAP_MS })
    m.ws.close()
  })

  it("is not fooled by an earlier socket's ping: a reconnected Mac is unknown until it pings", async () => {
    const owner = "live-recon"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Waking Mac")
    const first = await connect(t, team, mac)
    await first.until((s) => s.frames.some((f) => f.type === "hello"))
    await ping(first, owner, mac)
    // It slept, woke and reconnected: the old socket's ping is on record, the new socket has not pinged.
    const second = await connect(t, team, mac)
    await second.until((s) => s.frames.some((f) => f.type === "hello"))
    const p = (await inHub(owner, (hub) => hub.presence(mac))) as Record<string, unknown>
    expect(p).toMatchObject({ online: true, awake: null })
    expect(p).not.toHaveProperty("lastPingAgeMs")
    second.ws.close()
  })
})

describe("Mac liveness costs no extra wake", () => {
  const alarmOf = (owner: string) => runInDurableObject(hubOf(owner), (_hub, state) => state.storage.getAlarm())

  it("arms exactly the reap alarm when no phone is listening, and a flip look only while one is", async () => {
    const owner = "live-cost"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Cost Mac")
    const phone = await register(t, "phone", team)
    const started = Date.now()
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    await ping(m, owner, mac)

    // No phone socket: the alarm is the reap's (GONE_MS from the connect), and looking for flips asks for nothing more.
    const reap = await alarmOf(owner)
    expect(reap).not.toBeNull()
    expect(reap!).toBeGreaterThan(started + GONE_MS - 5_000)
    expect(await inHub(owner, (hub) => hub.announceFlips(Date.now()))).toBeUndefined()

    // A phone listens: one earlier look is armed, for when the Mac could first be asleep.
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    const flip = await alarmOf(owner)
    expect(flip!).toBeLessThan(reap!)
    expect(flip!).toBeLessThanOrEqual(Date.now() + ALIVE_WITHIN_MS + FLIP_GRACE_MS)
    expect(await inHub(owner, (hub) => hub.announceFlips(Date.now()))).toBeGreaterThan(Date.now())

    // That alarm finds the Mac awake, says nothing and chains the next look (never a tight loop).
    const seen = p.frames.length
    expect(await runDurableObjectAlarm(hubOf(owner))).toBe(true)
    const chained = await alarmOf(owner)
    expect(chained!).toBeGreaterThan(Date.now() + 15_000)
    expect(p.frames).toHaveLength(seen)

    // Once it fell asleep (announced), no further look is armed for it: only the reap remains.
    await inHub(owner, (hub) => hub.announceFlips(Date.now() + 60_000))
    await p.until((s) => presenceFrames(s, mac).some((f) => f.mac.awake === false))
    expect(await inHub(owner, (hub) => hub.announceFlips(Date.now() + 60_000))).toBeUndefined()

    // The phone leaves: the look is not chained again.
    p.ws.close()
    await new Promise((r) => setTimeout(r, 100))
    expect(await inHub(owner, (hub) => hub.announceFlips(Date.now()))).toBeUndefined()
    m.ws.close()
  })

  it("does not look at a Mac that never pinged (no verdict to flip), and leaves the reap chain as it was", async () => {
    const owner = "live-old"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Old Mac")
    const phone = await register(t, "phone", team)
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    const seen = p.frames.length
    expect(await inHub(owner, (hub) => hub.announceFlips(Date.now() + 10 * 60_000))).toBeUndefined()
    expect(await runDurableObjectAlarm(hubOf(owner))).toBe(true)
    expect(p.frames).toHaveLength(seen)
    // The reap still comes back for it (a new host before its first ping).
    const again = await runInDurableObject(hubOf(owner), (_hub, state) => state.storage.getAlarm())
    expect(again).not.toBeNull()
    expect(again!).toBeLessThanOrEqual(Date.now() + GONE_MS)
    m.ws.close()
    p.ws.close()
  })
})

describe("Mac liveness for old clients", () => {
  it("keeps every earlier presence field, and adds only awake and lastPingAgeMs", async () => {
    const owner = "live-old-shape"
    const team = `personal-${owner}`
    const t = await token(owner)
    const mac = await register(t, "mac", team, "Shape Mac")
    const phone = await register(t, "phone", team)
    const p = await connect(t, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    const m = await connect(t, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    await ping(m, owner, mac)
    await p.until((s) => presenceFrames(s, mac).some((f) => f.mac.online))
    const frame = presenceFrames(p, mac).find((f) => f.mac.online)!.mac
    expect(Object.keys(frame).filter((k) => !["awake", "lastPingAgeMs"].includes(k)).sort()).toEqual(["deviceId", "lastSeenAt", "name", "online", "quietMs"].sort())
    const row = (await call("GET", `/v1/teams/${team}/macs`, t)).json.macs.find((x: any) => x.deviceId === mac)
    expect(Object.keys(row).filter((k) => !["awake", "lastPingAgeMs"].includes(k)).sort()).toEqual(["deviceId", "lastSeenAt", "name", "online", "ownerUserId", "quietMs"].sort())
    m.ws.close()
    p.ws.close()
  })
})

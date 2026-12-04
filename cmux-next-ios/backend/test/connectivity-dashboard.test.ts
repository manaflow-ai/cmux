import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { afterEach, describe, expect, it, vi } from "vitest"
import { FRESH_MS, GONE_MS, userHubName, type TeamHub } from "../src/team-hub.ts"
import { call, connect, register, token, worker } from "./helpers.ts"

const hubOf = (owner: string) => {
  const ns = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB
  return ns.get(ns.idFromName(userHubName(owner)))
}

const ageSocket = (owner: string, mac: string, ms: number) =>
  runInDurableObject(hubOf(owner), (hub, state) => {
    for (const ws of state.getWebSockets(mac)) {
      const h = hub as unknown as { attach(ws: WebSocket): Record<string, unknown>; setAttach(ws: WebSocket, a: Record<string, unknown>): void }
      h.setAttach(ws, { ...h.attach(ws), connectedAt: Date.now() - ms })
    }
  })

describe("reconnection fixes in TeamHub and Worker", () => {
  afterEach(() => vi.restoreAllMocks())

  it("does not reap an awake Mac that sends JSON signaling frames even when auto-response ping is older than GONE_MS", async () => {
    const owner = "active-mac-user"
    const team = `personal-${owner}`
    const tok = await token(owner)
    const mac = await register(tok, "mac", team, "Active Mac")
    const phone = await register(tok, "phone", team)
    const m = await connect(tok, team, mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    const p = await connect(tok, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))

    // Mark the host as one that supports pings, and age connectedAt past GONE_MS.
    await runInDurableObject(hubOf(owner), (_hub, state) => {
      state.storage.sql.exec(`UPDATE macs SET last_ping_at = ? WHERE device_id = ?`, String(Date.now() - 200_000), mac)
    })
    await ageSocket(owner, mac, GONE_MS + 10_000)

    // The Mac sends a real JSON frame (mailbox_ack with empty results) proving it is awake.
    m.send({ type: "mailbox_ack", results: [] })
    await new Promise((r) => setTimeout(r, 80))

    // Alarm runs: because the Mac just spoke on the socket, it must NOT be closed with 4005 silent.
    await runDurableObjectAlarm(hubOf(owner))
    const listed = await call("GET", `/v1/teams/${team}/macs`, tok)
    const entry = listed.json.macs.find((x: any) => x.deviceId === mac)
    expect(entry).toMatchObject({ online: true })
    expect(entry.quietMs).toBeLessThan(FRESH_MS)
    expect(m.closed).toBe(false)

    m.ws.close()
    p.ws.close()
  })

  it("suppresses redundant presence online broadcast on fresh same-team Mac socket replacement, but broadcasts when stale", async () => {
    const owner = "replace-mac-user"
    const team = `personal-${owner}`
    const tok = await token(owner)
    const mac = await register(tok, "mac", team, "Replace Mac")
    const phone = await register(tok, "phone", team)
    const p = await connect(tok, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))

    // First Mac connect: phone hears online presence once.
    const m1 = await connect(tok, team, mac)
    await p.until((s) => s.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online).length === 1)

    // Fresh same-team reconnect: old socket closes with 4000, phone does NOT get a redundant online shockwave.
    const m2 = await connect(tok, team, mac)
    await m1.until((s) => s.closed)
    expect(m1.closeCode).toBe(4000)
    await new Promise((r) => setTimeout(r, 120))
    expect(p.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac)).toHaveLength(1)

    // Stale Mac wakes up and replaces its socket: phone MUST hear online presence so it knows the Mac is fresh again.
    await ageSocket(owner, mac, FRESH_MS + 10_000)
    const m3 = await connect(tok, team, mac)
    await m2.until((s) => s.closed)
    await p.until((s) => s.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online).length === 2)
    expect(p.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)!.mac.quietMs).toBeLessThan(FRESH_MS)

    m3.ws.close()
    p.ws.close()
  })

  it("distinguishes a recently bye-ended relay session as 403 session_ended for its parties while keeping non-parties at not_in_session", async () => {
    const owner = "bye-race-user"
    const team = `personal-${owner}`
    const tok = await token(owner)
    const mac = await register(tok, "mac", team, "Race Mac")
    const phone = await register(tok, "phone", team)
    const third = await register(tok, "phone", team)
    const p = await connect(tok, team, phone)
    const m = await connect(tok, team, mac)
    for (const s of [p, m]) await s.until((x) => x.frames.some((f) => f.type === "hello"))

    const sessionId = crypto.randomUUID()
    p.send({ type: "signal", to: mac, from: phone, sessionId, payload: { kind: "wg-init", publicKey: "k", endpoints: [], overlayIP: "10.77.0.2" } })
    await m.until((s) => s.frames.some((f) => f.type === "signal" && f.sessionId === sessionId))
    const macTicket = m.frames.find((f) => f.type === "signal" && f.sessionId === sessionId)!.relayTicket as string
    m.send({ type: "signal", to: phone, from: mac, sessionId, payload: { kind: "wg-resp", publicKey: "k", endpoints: [], overlayIP: "10.77.0.1" } })
    await p.until((s) => s.frames.some((f) => f.type === "signal" && f.sessionId === sessionId))

    // Phone sends bye while Mac races into relay join.
    p.send({ type: "signal", to: mac, from: phone, sessionId, payload: { kind: "bye", reason: "superseded" } })
    await m.until((s) => s.frames.some((f) => f.type === "signal" && f.payload?.kind === "bye"))

    const macJoin = await worker.fetch(`https://api.test/v1/relay/${sessionId}?deviceId=${mac}`, {
      headers: { Upgrade: "websocket", authorization: `Bearer ${tok}`, "x-cmux-relay-ticket": macTicket }
    })
    expect(macJoin.status).toBe(403)
    expect((await macJoin.json()) as any).toMatchObject({ error: { code: "session_ended" } })

    // A non-party or bad ticket still gets generic not_in_session (no session existence leak).
    const thirdJoin = await worker.fetch(`https://api.test/v1/relay/${sessionId}?deviceId=${third}`, {
      headers: { Upgrade: "websocket", authorization: `Bearer ${tok}`, "x-cmux-relay-ticket": macTicket }
    })
    expect(thirdJoin.status).toBe(403)
    expect((await thirdJoin.json()) as any).toMatchObject({ error: { code: "not_in_session" } })

    p.ws.close()
    m.ws.close()
  })

  it("does not insert an orphan 24h session row when dialing an offline Mac", async () => {
    const owner = "offline-dial-user"
    const team = `personal-${owner}`
    const tok = await token(owner)
    const mac = await register(tok, "mac", team, "Offline Mac")
    const phone = await register(tok, "phone", team)
    const p = await connect(tok, team, phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))

    const sessionId = crypto.randomUUID()
    p.send({ type: "signal", to: mac, from: phone, sessionId, payload: { kind: "wg-init", publicKey: "k", endpoints: [], overlayIP: "10.77.0.2" } })
    await p.until((s) => s.frames.some((f) => f.type === "error" && f.code === "offline"))

    const count = await runInDurableObject(hubOf(owner), (_hub, state) =>
      state.storage.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM sessions WHERE session_id = ?`, sessionId).toArray()[0]?.n ?? 0
    )
    expect(count).toBe(0)
    p.ws.close()
  })
})

describe("per-account connectivity telemetry API", () => {
  afterEach(() => vi.restoreAllMocks())

  it("records link_stat samples privately per account while keeping console.log anonymous, and serves summary, series, and events", async () => {
    const logged: Array<Record<string, unknown>> = []
    vi.spyOn(console, "log").mockImplementation((...args: Array<unknown>) => {
      try {
        const j = JSON.parse(String(args[0]))
        if (j?.event === "link_stat") logged.push(j)
      } catch {}
    })

    const owner = "dash-alice"
    const team = `personal-${owner}`
    const tok = await token(owner)
    const mac = await register(tok, "mac", team, "Austin MacBook Pro")
    const phone = await register(tok, "phone", team, "Austin iPhone")
    const m = await connect(tok, team, mac)
    const p = await connect(tok, team, phone)
    for (const s of [m, p]) await s.until((x) => x.frames.some((f) => f.type === "hello"))

    const session1 = crypto.randomUUID()
    const session2 = crypto.randomUUID()

    // Phone sends link_stat frames carrying optional macDeviceId + sessionId.
    p.send({
      type: "link_stat",
      v: 1,
      transport: "wireguard",
      path: "direct",
      reason: "first",
      setupMs: 420,
      rtt: { n: 5, p50: 14, p95: 28, max: 35 },
      pings: 10,
      lost: 0,
      switches: 0,
      upS: 1,
      macDeviceId: mac,
      sessionId: session1
    })
    p.send({
      type: "link_stat",
      v: 1,
      transport: "wireguard",
      path: "turn-tls",
      reason: "end",
      end: "keepalive",
      rtt: { n: 4, p50: 82, p95: 140, max: 180 },
      pings: 20,
      lost: 2,
      switches: 2,
      upS: 2,
      macDeviceId: mac,
      sessionId: session2
    })
    // Wait until hub processed both frames.
    p.send({ type: "nonsense" })
    await p.until((s) => s.frames.some((f) => f.type === "error"))

    // Public console.log stays 100% anonymous (no mac/phone/session IDs!).
    expect(logged).toHaveLength(2)
    for (const line of logged) {
      expect(JSON.stringify(line)).not.toContain(mac)
      expect(JSON.stringify(line)).not.toContain(phone)
      expect(JSON.stringify(line)).not.toContain(session1)
      expect(JSON.stringify(line)).not.toContain(session2)
    }

    // Client posts structured telemetry events for its own device.
    const postRes = await call("POST", "/v1/me/connectivity/events", tok, {
      deviceId: phone,
      events: [
        { kind: "dial_ok", macId: mac, sessionId: session1, durationMs: 420, path: "direct", rttMs: 14 },
        { kind: "dial_fail", macId: mac, detail: "timeout" },
        { kind: "roam", macId: mac, sessionId: session1, durationMs: 650, detail: "wifi_to_cell" },
        { kind: "probe_timeout", macId: mac, sessionId: session2, detail: "quick_probe" }
      ]
    })
    expect(postRes).toEqual({ status: 202, json: { accepted: 4 } })

    // Summary aggregates caller's own samples + events + live Mac status.
    const summary = await call("GET", `/v1/me/connectivity/summary?window=24h&macId=${mac}`, tok)
    expect(summary.status).toBe(200)
    expect(summary.json.kpis).toMatchObject({
      samplesCount: 2,
      connectCount: 1,
      connectFailures: 1,
      connectSuccessRate: 0.5,
      endCount: 1,
      shortLivedDrops: 1,
      shortLivedDropRate: 1,
      setupP50Ms: 420,
      rttP50Ms: 14,
      rttP95Ms: 140,
      pathSwitches: 2,
      roamCount: 1,
      probeTimeouts: 1
    })
    expect(summary.json.pathMix).toMatchObject({ direct: 1, "turn-tls": 1 })
    expect(summary.json.endReasons).toMatchObject({ keepalive: 1 })
    expect(summary.json.macs).toHaveLength(1)
    expect(summary.json.macs[0]).toMatchObject({
      deviceId: mac,
      name: "Austin MacBook Pro",
      online: true,
      lastPath: "turn-tls",
      shortLivedDrops: 1
    })

    // Series returns time-bucketed metrics.
    const series = await call("GET", "/v1/me/connectivity/series?window=1h", tok)
    expect(series.status).toBe(200)
    expect(series.json.buckets.length).toBeGreaterThanOrEqual(12)
    const lastBucket = series.json.buckets.at(-1)
    expect(lastBucket).toMatchObject({ samples: 2, directCount: 1, turnCount: 1, switches: 2, drops: 1, shortLivedDrops: 1, roams: 1 })

    // Events lists chronological hub + client events with Mac name resolved.
    const events = await call("GET", "/v1/me/connectivity/events?window=24h&limit=20", tok)
    expect(events.status).toBe(200)
    expect(events.json.events.some((e: any) => e.kind === "roam" && e.macName === "Austin MacBook Pro")).toBe(true)
    expect(events.json.events.some((e: any) => e.kind === "mac_connect" && e.source === "hub")).toBe(true)

    // Another user (bob) sees zero of alice's data and cannot post events for alice's device.
    const bob = await token("bob")
    const bobSummary = await call("GET", "/v1/me/connectivity/summary?window=24h", bob)
    expect(bobSummary.status).toBe(200)
    expect(bobSummary.json.kpis.samplesCount).toBe(0)
    expect(bobSummary.json.macs).toHaveLength(0)
    const bobPost = await call("POST", "/v1/me/connectivity/events", bob, {
      deviceId: phone,
      events: [{ kind: "dial_ok" }]
    })
    expect(bobPost.status).toBe(403)

    // CORS preflight allows cmux dashboard origins and rejects unknown origins.
    const okPreflight = await worker.fetch("https://api.test/v1/me/connectivity/summary", {
      method: "OPTIONS",
      headers: { Origin: "https://cmux.com" }
    })
    expect(okPreflight.status).toBe(204)
    expect(okPreflight.headers.get("access-control-allow-origin")).toBe("https://cmux.com")
    const badPreflight = await worker.fetch("https://api.test/v1/me/connectivity/summary", {
      method: "OPTIONS",
      headers: { Origin: "https://evil.example" }
    })
    expect(badPreflight.status).toBe(403)

    // Account deletion purges connectivity telemetry too.
    const del = await call("DELETE", "/v1/me", tok)
    expect(del.status).toBe(200)
    const after = await call("GET", "/v1/me/connectivity/summary?window=24h", tok)
    expect(after.status).toBe(200)
    expect(after.json.kpis.samplesCount).toBe(0)
    expect(after.json.kpis.roamCount).toBe(0)

    m.ws.close()
    p.ws.close()
  })
})

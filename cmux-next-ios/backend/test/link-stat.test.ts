import { afterEach, describe, expect, it, vi } from "vitest"
import { linkStatLine, MAX_LINK_STAT_FRAME } from "../src/team-hub.ts"
import { connect, register, token } from "./helpers.ts"

// A phone's link_stat as cmux-mobile-link sends it (link_stat.rs, PROTOCOL.md "Link stats").
const stat = (over: Record<string, unknown> = {}) => ({
  type: "link_stat",
  v: 1,
  transport: "wireguard",
  path: "turn-tls",
  reason: "first",
  setupMs: 812,
  marks: { signaling_open: 120, dial_start: 130, link_ready: 700, first_pong: 812 },
  rtt: { n: 3, p50: 41, p95: 77, max: 80 },
  pings: 3,
  lost: 0,
  switches: 1,
  net: "cellular",
  upS: 2,
  lib: "0.1.0",
  ...over
})

const ingress = { colo: "SJC", country: "US", continent: "NA" }

// What a transport change should move (PROTOCOL.md "Link stats", "What a build changed").
const proof = {
  app: "1.2.0+812",
  sha: "1d31410dac94",
  cfg: "TestFlight",
  busyRtt: { n: 12, p50: 110, p95: 480, max: 900 },
  moved: { n: 1, p50: 81, p95: 81, max: 81 },
  probes: { n: 24, late: 3, lane: 2, lost: 1 },
  repair: { on: 2, rebuilt: 40 },
  held: { ms: 14_800, kib: 32_768 },
  upPeakKib: 2_246,
  downPeakKib: 9_100
}

describe("link_stat log line", () => {
  it("keeps fixed words and clamped numbers, and adds where the phone entered and where its hub runs", () => {
    expect(linkStatLine(stat(), "phone", ingress, "LAX")).toEqual({
      event: "link_stat",
      v: 1,
      kind: "phone",
      transport: "wireguard",
      path: "turn-tls",
      reason: "first",
      pings: 3,
      lost: 0,
      setupMs: 812,
      marks: { signaling_open: 120, dial_start: 130, link_ready: 700, first_pong: 812 },
      rttN: 3,
      rttP50: 41,
      rttP95: 77,
      rttMax: 80,
      switches: 1,
      net: "cellular",
      upS: 2,
      lib: "0.1.0",
      ingressColo: "SJC",
      country: "US",
      continent: "NA",
      hubColo: "LAX"
    })
  })

  it("accepts hop paths and bounds hop repair counters", () => {
    const line = linkStatLine(
      stat({ path: "hop", hop: { srttMs: 712, lossPermille: 12, resent: 8, repaired: 3 } }),
      "phone",
      ingress,
      "LAX"
    )!
    expect(line).toMatchObject({ path: "hop", hopSrttMs: 712, hopLossPermille: 12, hopResent: 8, hopRepaired: 3 })
    const bounded = linkStatLine(
      stat({ path: "hop", hop: { srttMs: 1e12, lossPermille: 1e12, resent: 1e12, repaired: 1e12 } }),
      "phone",
      undefined,
      null
    )!
    expect(bounded).toMatchObject({ hopSrttMs: 600_000, hopLossPermille: 1_000, hopResent: 100_000, hopRepaired: 100_000 })
  })

  it("clamps numbers, drops unknown marks, words and free text, and never copies an id", () => {
    const line = linkStatLine(
      stat({
        setupMs: 1e12,
        marks: { first_pong: 5, "x 10.0.0.1": 3, link_ready: "soon" },
        rtt: { n: 2, p50: 1e9, p95: 1e9, max: 1e9 },
        pings: 1e9,
        net: "wifi 192.168.1.1",
        end: "app",
        lib: "a version with spaces",
        deviceId: "6f1c7a6e-0000-4000-8000-000000000000",
        userId: "alice"
      }),
      "phone",
      undefined,
      null
    )!
    expect(line.setupMs).toBe(600_000)
    expect(line.marks).toEqual({ first_pong: 5 })
    expect(line.rttP95).toBe(600_000)
    expect(line.pings).toBe(100_000)
    expect(line.net).toBeUndefined()
    // `end` only on an end stat.
    expect(line.end).toBeUndefined()
    expect(line.lib).toBeUndefined()
    expect(JSON.stringify(line)).not.toMatch(/alice|6f1c7a6e|10\.0\.0\.1|192\.168/)
    expect(line).toMatchObject({ ingressColo: null, country: null, continent: null, hubColo: null })
    expect(linkStatLine(stat({ reason: "end", end: "keepalive" }), "phone", ingress, null)!.end).toBe("keepalive")
  })

  it("keeps how the link left the device (proxy, inspected) and drops any other word", () => {
    expect(linkStatLine(stat({ egress: "inspected" }), "phone", ingress, null)!.egress).toBe("inspected")
    expect(linkStatLine(stat({ egress: "proxy" }), "phone", ingress, null)!.egress).toBe("proxy")
    expect(linkStatLine(stat({ egress: "proxy.corp:3128" }), "phone", ingress, null)!.egress).toBeUndefined()
    expect(linkStatLine(stat(), "phone", ingress, null)!.egress).toBeUndefined()
  })

  it("logs which protocol mapped the Mac's endpoint and whether the route uses it, fixed words only", () => {
    expect(linkStatLine(stat({ path: "direct", portmap: { by: "pcp", used: true } }), "phone", ingress, null)).toMatchObject({ path: "direct", portmapBy: "pcp", portmapUsed: true })
    expect(linkStatLine(stat({ portmap: { by: "upnp", used: false } }), "phone", ingress, null)).toMatchObject({ portmapBy: "upnp", portmapUsed: false })
    for (const bad of [{ by: "203.0.113.7", used: true }, { by: "pcp", used: "yes" }, "pcp", null]) {
      const line = linkStatLine(stat({ portmap: bad }), "phone", ingress, null)!
      expect(line.portmapBy).toBeUndefined()
      expect(line.portmapUsed).toBeUndefined()
    }
  })

  it("flattens keystroke round trips and keeps at most six clamped spikes", () => {
    const line = linkStatLine(
      stat({
        echo: { n: 40, p50: 45, p95: 140, p99: 1900, max: 1900 },
        ack: { n: 40, p50: 38, p95: 120, p99: 1e9, max: 1e9 },
        spikeCount: 9,
        spikes: [[1940, 1880, 1900], [62, -1, 400], [5, 30, "slow"], [1, 2], [3, 4, 5], [6, 7, 8], [9, 10, 11], [12, 13, 14], [15, 16, 17]]
      }),
      "phone",
      ingress,
      null
    )!
    expect(line).toMatchObject({ echoN: 40, echoP50: 45, echoP95: 140, echoP99: 1900, echoMax: 1900, ackP99: 600_000, spikeCount: 9 })
    // The first six entries are read, malformed ones dropped; -1 is "no answer yet".
    expect(line.spikes).toEqual([[1940, 1880, 1900], [62, -1, 400], [3, 4, 5], [6, 7, 8]])
    expect(linkStatLine(stat({ echo: "fast", spikes: "none" }), "phone", ingress, null)).not.toHaveProperty("echoN")
  })

  it("flattens the outbox wait in µs, clamped to 600 s", () => {
    const line = linkStatLine(
      stat({ outboxUs: { n: 5000, p50: 180, p95: 900, p99: 4200, max: 1e12 } }),
      "phone",
      ingress,
      null
    )!
    expect(line).toMatchObject({ outboxUsN: 5000, outboxUsP50: 180, outboxUsP95: 900, outboxUsP99: 4200, outboxUsMax: 600_000_000 })
    expect(linkStatLine(stat({ outboxUs: [1, 2] }), "phone", ingress, null)).not.toHaveProperty("outboxUsN")
  })

  it("keeps what a build changed, flattened, beside the fields an older phone sends", () => {
    const line = linkStatLine(stat(proof), "phone", ingress, "LAX")!
    expect(line).toMatchObject({
      app: "1.2.0+812",
      sha: "1d31410dac94",
      cfg: "TestFlight",
      busyRttN: 12,
      busyRttP50: 110,
      busyRttP95: 480,
      busyRttMax: 900,
      movedN: 1,
      movedP50: 81,
      movedP95: 81,
      movedMax: 81,
      probesN: 24,
      probesLate: 3,
      probesLane: 2,
      probesLost: 1,
      repairOn: 2,
      repairRebuilt: 40,
      heldMs: 14_800,
      heldKib: 32_768,
      upPeakKib: 2_246,
      downPeakKib: 9_100
    })
    // The older fields read exactly as they did without the new ones.
    const before = linkStatLine(stat(), "phone", ingress, "LAX")!
    for (const [key, value] of Object.entries(before)) expect(line[key]).toEqual(value)
    // An older phone's frame gains nothing.
    for (const key of Object.keys(line)) {
      if (!(key in before)) expect(Object.keys(proof).some((field) => key === field || key.startsWith(field))).toBe(true)
    }
    expect(Object.keys(before).some((key) => /^(app|sha|cfg|busyRtt|moved|probes|repair|held|upPeak|downPeak|end)/.test(key))).toBe(false)
  })

  it("says what the link was doing when it closed only on the end stat", () => {
    expect(linkStatLine(stat({ reason: "end", end: "app", endBusy: true, endProbe: false }), "phone", ingress, null)).toMatchObject({ end: "app", endBusy: true, endProbe: false })
    const periodic = linkStatLine(stat({ reason: "periodic", endBusy: true, endProbe: true }), "phone", ingress, null)!
    expect(periodic).not.toHaveProperty("endBusy")
    expect(periodic).not.toHaveProperty("endProbe")
    const worded = linkStatLine(stat({ reason: "end", end: "app", endBusy: "yes", endProbe: 1 }), "phone", ingress, null)!
    expect(worded).not.toHaveProperty("endBusy")
    expect(worded).not.toHaveProperty("endProbe")
  })

  it("names a build only in fixed shapes and clamps every new number", () => {
    const line = linkStatLine(
      stat({
        app: "Alice's iPhone build",
        sha: "1D31410DAC94",
        cfg: "Nightly",
        busyRtt: { n: 1e9, p50: 1e9, p95: 1e9, max: 1e9 },
        moved: { n: 2, p50: 81, p95: "slow", max: 81 },
        probes: { n: 1e9, late: 1e9, lane: 1e9, lost: 1e9 },
        repair: { on: 1e9, rebuilt: 1e9 },
        held: { ms: 1e12, kib: 1e12 },
        upPeakKib: 1e12,
        downPeakKib: -4
      }),
      "phone",
      ingress,
      null
    )!
    expect(line).not.toHaveProperty("app")
    expect(line).not.toHaveProperty("sha")
    expect(line).not.toHaveProperty("cfg")
    expect(line).toMatchObject({ busyRttN: 100_000, busyRttP50: 600_000, busyRttP95: 600_000, busyRttMax: 600_000 })
    expect(line).not.toHaveProperty("movedN")
    expect(line).toMatchObject({ probesN: 100_000, probesLate: 100_000, probesLane: 100_000, probesLost: 100_000 })
    expect(line).toMatchObject({ repairOn: 100_000, repairRebuilt: 100_000, heldMs: 600_000, heldKib: 10_485_760, upPeakKib: 10_485_760 })
    expect(line).not.toHaveProperty("downPeakKib")
    // A longer commit, a version with a path or a device name in it, and fields of the wrong shape: dropped, and
    // the stat is still logged.
    for (const bad of [
      { sha: "1d31410dac948d9e0f" },
      { sha: "../../etc" },
      { app: "1.2.0" },
      { app: "1.2.0+812/Users/alice" },
      { busyRtt: [1, 2, 3] },
      { moved: "81" },
      { probes: null },
      { repair: 2 },
      { held: { ms: 0, kib: 9 } }
    ]) {
      const dropped = linkStatLine(stat(bad), "phone", ingress, null)!
      expect(dropped.rttP50).toBe(41)
      expect(Object.keys(dropped).some((key) => /^(app|sha|busyRtt|moved|probes|repair|held)/.test(key))).toBe(false)
    }
    expect(JSON.stringify(line)).not.toMatch(/Alice|iPhone build|Nightly/)
  })

  it("rejects a malformed stat", () => {
    for (const bad of [{ v: 2 }, { transport: "carrier-pigeon" }, { path: "10.0.0.1:443" }, { reason: "because" }, { pings: -1 }, { lost: "none" }, { pings: Number.NaN }]) {
      expect(linkStatLine(stat(bad), "phone", ingress, null)).toBeNull()
    }
  })
})

describe("link_stat on the signaling socket", () => {
  afterEach(() => vi.restoreAllMocks())

  it("logs one line per accepted stat and never answers, malformed or not", async () => {
    const logged: Array<Record<string, unknown>> = []
    vi.spyOn(console, "log").mockImplementation((...args: Array<unknown>) => {
      try {
        const j = JSON.parse(String(args[0]))
        if (j?.event === "link_stat") logged.push(j)
      } catch {}
    })
    const alice = await token("alice")
    const phone = await register(alice, "phone", "team-a")
    const p = await connect(alice, "team-a", phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    p.send(stat())
    // Malformed and too-soon stats are dropped silently: a session-less error would fail the phone's dials.
    p.send(stat({ transport: "nope" }))
    p.send(stat({ reason: "periodic" }))
    p.ws.send(JSON.stringify(stat({ marks: { first_pong: 1, pad: "x".repeat(MAX_LINK_STAT_FRAME) } })))
    // A frame the hub does answer, so the stats before it were all handled when its answer comes.
    p.send({ type: "nonsense" })
    await p.until((s) => s.frames.some((f) => f.type === "error"))
    expect(p.frames.filter((f) => f.type === "error")).toEqual([{ type: "error", code: "bad_request", message: "unknown frame type" }])
    expect(logged).toHaveLength(1)
    expect(logged[0]).toMatchObject({ event: "link_stat", kind: "phone", transport: "wireguard", path: "turn-tls", reason: "first", rttP50: 41 })
    expect(JSON.stringify(logged[0])).not.toContain(phone)
    // The end stat is logged even right after another.
    p.send(stat({ reason: "end", end: "app" }))
    p.send({ type: "nonsense" })
    await p.until((s) => s.frames.filter((f) => f.type === "error").length === 2)
    expect(logged.map((l) => l.reason)).toEqual(["first", "end"])
    p.ws.close()
  })

  it("logs an older phone's stat and a newer one's on the same socket, the largest a phone sends included", async () => {
    const logged: Array<Record<string, unknown>> = []
    vi.spyOn(console, "log").mockImplementation((...args: Array<unknown>) => {
      try {
        const j = JSON.parse(String(args[0]))
        if (j?.event === "link_stat") logged.push(j)
      } catch {}
    })
    const alice = await token("alice")
    const phone = await register(alice, "phone", "team-a")
    const p = await connect(alice, "team-a", phone)
    await p.until((s) => s.frames.some((f) => f.type === "hello"))
    // The older frame, then the end stat (exempt from the gap) with every new field at its largest.
    p.send(stat())
    const wide = { n: 100_000, p50: 600_000, p95: 600_000, p99: 600_000, max: 600_000 }
    const largest = stat({
      reason: "end",
      end: "transport",
      ...proof,
      echo: wide,
      ack: wide,
      busyRtt: wide,
      moved: wide,
      probes: { n: 100_000, late: 100_000, lane: 100_000, lost: 100_000 },
      repair: { on: 100_000, rebuilt: 100_000 },
      held: { ms: 600_000, kib: 10_485_760 },
      upPeakKib: 10_485_760,
      downPeakKib: 10_485_760,
      endBusy: true,
      endProbe: true
    })
    expect(JSON.stringify(largest).length).toBeLessThan(MAX_LINK_STAT_FRAME)
    p.send(largest)
    p.send({ type: "nonsense" })
    await p.until((s) => s.frames.some((f) => f.type === "error"))
    expect(logged.map((l) => l.reason)).toEqual(["first", "end"])
    expect(logged[0]).not.toHaveProperty("sha")
    expect(logged[1]).toMatchObject({ sha: "1d31410dac94", cfg: "TestFlight", busyRttP95: 600_000, movedN: 100_000, heldKib: 10_485_760, endBusy: true, endProbe: true })
    expect(JSON.stringify(logged[1])).not.toContain(phone)
    p.ws.close()
  })

  it("ignores a Mac's stat", async () => {
    const logged: Array<unknown> = []
    vi.spyOn(console, "log").mockImplementation((...args: Array<unknown>) => {
      if (String(args[0]).includes('"link_stat"')) logged.push(args[0])
    })
    const alice = await token("alice")
    const mac = await register(alice, "mac", "team-a")
    const m = await connect(alice, "team-a", mac)
    await m.until((s) => s.frames.some((f) => f.type === "hello"))
    m.send(stat())
    m.send({ type: "nonsense" })
    await m.until((s) => s.frames.some((f) => f.type === "error"))
    expect(logged).toHaveLength(0)
    m.ws.close()
  })
})

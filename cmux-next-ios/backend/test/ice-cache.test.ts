import { createExecutionContext, env as workerEnv, waitOnExecutionContext } from "cloudflare:test"
import { afterEach, expect, it, vi } from "vitest"
import type { Env } from "../src/env.ts"
import { cachedIceServers, forgetIsolateIce, hopServers, STUN } from "../src/ice.ts"

const bindings = () => ({
  ...workerEnv, ENVIRONMENT: "test", TURN_KEY_ID: crypto.randomUUID(), TURN_KEY_API_TOKEN: "test-token", ICE_TTL_SECONDS: "300"
} as Env)
const minted = (name: string) => Response.json({ iceServers: [{ urls: ["turn:relay.test:3478"], username: name, credential: "test" }] })
afterEach(() => vi.restoreAllMocks())

it("retains TURN across a failed refresh, then refuses it inside the expiry margin", async () => {
  const env = bindings()
  const now = Date.now()
  const time = vi.spyOn(Date, "now").mockReturnValue(now)
  const fetcher = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(minted("first")).mockImplementation(async () => new Response(null, { status: 503 }))
  const ctx = createExecutionContext()
  expect((await cachedIceServers(env, ctx)).turn).toBe(true)
  await waitOnExecutionContext(ctx)

  time.mockReturnValue(now + 151_000)
  const stale = createExecutionContext()
  const hits = await Promise.all([cachedIceServers(env, stale), cachedIceServers(env, stale)])
  for (const hit of hits) {
    expect(hit).toMatchObject({ turn: true, ttl: 149 })
    expect(hit.iceServers).toContainEqual(expect.objectContaining({ username: "first" }))
  }
  await waitOnExecutionContext(stale)
  expect(fetcher).toHaveBeenCalledTimes(2)
  const retry = createExecutionContext()
  expect((await cachedIceServers(env, retry)).turn).toBe(true)
  await waitOnExecutionContext(retry)

  time.mockReturnValue(now + 270_000)
  const expired = createExecutionContext()
  expect(await cachedIceServers(env, expired)).toMatchObject({ turn: false, iceServers: [{ urls: [STUN] }] })
  fetcher.mockResolvedValueOnce(minted("replacement"))
  expect((await cachedIceServers(env, expired)).iceServers).toContainEqual(expect.objectContaining({ username: "replacement" }))
  await waitOnExecutionContext(expired)
})

it("mints scoped hop tickets only when a PoP and secret are configured", async () => {
  const env = { ...bindings(), HOP_RELAY_URL: "hop://relay.example:7422", HOP_RELAY_TICKET_SECRET: "s".repeat(32) }
  const [first] = await hopServers(env, 3600)
  const [second] = await hopServers(env, 3600)
  expect(first?.url).toBe(env.HOP_RELAY_URL)
  expect(first?.ticket).toMatch(/^hop1\.[0-9a-f-]{36}\.\d+\.[A-Za-z0-9_-]+$/)
  expect(second?.ticket).not.toBe(first?.ticket)
  expect(await hopServers({ ...env, HOP_RELAY_TICKET_SECRET: "short" }, 3600)).toEqual([])
})

it("separates TURN keys and environments and requires the minting bindings", async () => {
  const env = bindings()
  const ctx = createExecutionContext()
  const fetcher = vi.spyOn(globalThis, "fetch")
  for (const [bindings, name] of [[env, "first"], [{ ...env, ENVIRONMENT: "other" }, "second"], [{ ...env, TURN_KEY_ID: crypto.randomUUID() }, "third"]] as const) {
    fetcher.mockResolvedValueOnce(minted(name))
    expect((await cachedIceServers(bindings, ctx)).iceServers).toContainEqual(expect.objectContaining({ username: name }))
  }
  expect((await cachedIceServers({ ...env, TURN_KEY_API_TOKEN: undefined }, ctx)).turn).toBe(false)
  await waitOnExecutionContext(ctx)
  expect(fetcher).toHaveBeenCalledTimes(3)
})

it("returns STUN on a cold deadline and keeps a late TURN mint for the next caller", async () => {
  const env = bindings()
  const ctx = createExecutionContext()
  let finish!: (response: Response) => void
  const slow = new Promise<Response>((resolve) => { finish = resolve })
  const fetcher = vi.spyOn(globalThis, "fetch").mockReturnValueOnce(slow)
  const fallback = await cachedIceServers(env, ctx)
  expect(fallback).toMatchObject({ turn: false, ttl: 60, iceServers: [{ urls: [STUN] }] })
  finish(minted("late"))
  await waitOnExecutionContext(ctx)
  const next = createExecutionContext()
  expect((await cachedIceServers(env, next)).iceServers).toContainEqual(expect.objectContaining({ username: "late" }))
  expect(fetcher).toHaveBeenCalledTimes(1)
  await waitOnExecutionContext(next)
})

it("includes a slow shared lookup in the cold deadline and reuses its eventual hit", async () => {
  const issuedAt = Date.now()
  const entry = {
    issuedAt, usableUntil: issuedAt + 270_000,
    answer: { turn: true, ttl: 300, iceServers: [{ urls: ["turn:relay.test:3478"], username: "stored", credential: "test" }] }
  }
  let found!: (value: typeof entry) => void
  const lookup = new Promise<typeof entry>((resolve) => { found = resolve })
  const readIce = vi.fn(() => lookup)
  const env = { ...bindings(), TEAM_HUB: { idFromName: () => "cache", get: () => ({ readIce }) } } as unknown as Env
  const fetcher = vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("unexpected mint"))
  const ctx = createExecutionContext()
  const fallback = await cachedIceServers(env, ctx)
  expect(fallback.turn).toBe(false)
  found(entry)
  await waitOnExecutionContext(ctx)
  const next = createExecutionContext()
  expect((await cachedIceServers(env, next)).iceServers).toEqual(entry.answer.iceServers)
  expect(readIce).toHaveBeenCalledTimes(1)
  expect(fetcher).not.toHaveBeenCalled()
  await waitOnExecutionContext(next)
})

it("mints credentials for our own relay without calling Cloudflare", async () => {
  const env = { ...bindings(), TURN_SELF_URLS: "turn:relay.test:3478?transport=udp, turn:relay.test:443?transport=udp, turns:relay.test:443?transport=tcp", TURN_SELF_SECRET: "s3cret" } as Env
  const fetcher = vi.spyOn(globalThis, "fetch")
  const now = Date.now()
  const answer = await cachedIceServers(env, createExecutionContext())
  expect(fetcher).not.toHaveBeenCalled()
  expect(answer.turn).toBe(true)
  const own = answer.iceServers.find((s) => s.urls.some((u) => u.startsWith("turns:")))!
  expect(own.urls).toEqual(["turn:relay.test:3478?transport=udp", "turn:relay.test:443?transport=udp", "turns:relay.test:443?transport=tcp"])
  const [exp] = own.username!.split(":")
  expect(Number(exp)).toBeGreaterThan(Math.floor(now / 1000) + 299)
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode("s3cret"), { name: "HMAC", hash: "SHA-1" }, false, ["verify"])
  const mac = Uint8Array.from(atob(own.credential!), (c) => c.charCodeAt(0))
  expect(await crypto.subtle.verify("HMAC", key, mac, new TextEncoder().encode(own.username!))).toBe(true)
})

it("mints one server per relay secret, each relay under its own", async () => {
  const env = { ...bindings(), TURN_SELF_URLS: "turn:relay.test:3478?transport=udp, turns:relay-b.test:443?transport=tcp, turn:nosecret.test:3478", TURN_SELF_SECRET: "s3cret", TURN_SELF_SECRET_RELAY_B_TEST: "other" } as unknown as Env
  const fetcher = vi.spyOn(globalThis, "fetch")
  const answer = await cachedIceServers(env, createExecutionContext())
  expect(fetcher).not.toHaveBeenCalled()
  const own = answer.iceServers.filter((s) => s.username?.endsWith(":cmux"))
  expect(own.map((s) => s.urls)).toEqual([["turn:relay.test:3478?transport=udp", "turn:nosecret.test:3478"], ["turns:relay-b.test:443?transport=tcp"]])
  for (const [server, secret] of [[own[0]!, "s3cret"], [own[1]!, "other"]] as const) {
    const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-1" }, false, ["verify"])
    const mac = Uint8Array.from(atob(server.credential!), (c) => c.charCodeAt(0))
    expect(await crypto.subtle.verify("HMAC", key, mac, new TextEncoder().encode(server.username!))).toBe(true)
  }
})

it("keeps Cloudflare on the cached path when no own-relay URL is accepted", async () => {
  const env = { ...bindings(), TURN_SELF_URLS: "relay.test, https://relay.test", TURN_SELF_SECRET: "s3cret" } as Env
  const fetcher = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(minted("cloudflare"))
  const ctx = createExecutionContext()
  const answers = [await cachedIceServers(env, ctx), await cachedIceServers(env, ctx)]
  for (const answer of answers) expect(answer.iceServers).toContainEqual(expect.objectContaining({ username: "cloudflare" }))
  await waitOnExecutionContext(ctx)
  expect(fetcher).toHaveBeenCalledTimes(1)
})

// RFD 0142 C3: the shared Durable Object sits in one region; a far colo pays a round trip to it on every isolate
// miss. Modelled here as a 120 ms read (a cross-ocean RTT, assumed), against this colo's Cache API.
const DO_RTT_MS = 120
const farHub = () => {
  const issuedAt = Date.now()
  const entry = {
    issuedAt, usableUntil: issuedAt + 270_000,
    answer: { turn: true, ttl: 300, iceServers: [{ urls: ["turn:relay.test:3478"], username: "stored", credential: "test" }] }
  }
  const readIce = vi.fn(() => new Promise<typeof entry>((resolve) => setTimeout(() => resolve(entry), DO_RTT_MS)))
  const writeIce = vi.fn(async () => {})
  return { readIce, writeIce, TEAM_HUB: { idFromName: () => "cache", get: () => ({ readIce, writeIce }) } }
}

async function coldIsolate(env: Env, n: number): Promise<Array<number>> {
  const times: Array<number> = []
  await Promise.all(Array.from({ length: n }, async () => {
    const ctx = createExecutionContext()
    const started = performance.now()
    const answer = await cachedIceServers(env, ctx)
    times.push(performance.now() - started)
    expect(answer.iceServers).toContainEqual(expect.objectContaining({ username: "stored" }))
    await waitOnExecutionContext(ctx)
  }))
  return times.sort((a, b) => a - b)
}
const pct = (sorted: Array<number>, p: number) => sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * p))]!

it("reads TURN from the colo cache on an isolate miss only when ICE_COLO_CACHE=on", async () => {
  vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("unexpected mint"))
  const off = farHub()
  const offEnv = { ...bindings(), TEAM_HUB: off.TEAM_HUB } as unknown as Env
  const offTimes: Array<number> = []
  for (let i = 0; i < 8; i++) {
    forgetIsolateIce()
    offTimes.push(...await coldIsolate(offEnv, 1))
  }
  expect(off.readIce).toHaveBeenCalledTimes(8)

  const on = farHub()
  const onEnv = { ...bindings(), ICE_COLO_CACHE: "on", TEAM_HUB: on.TEAM_HUB } as unknown as Env
  forgetIsolateIce()
  await coldIsolate(onEnv, 1) // the colo's first request reads the Durable Object and fills the colo cache
  const onTimes: Array<number> = []
  for (let i = 0; i < 8; i++) {
    forgetIsolateIce()
    onTimes.push(...await coldIsolate(onEnv, 1))
  }
  expect(on.readIce).toHaveBeenCalledTimes(1)

  // Start each burst with an empty isolate cache and record timings for diagnosis.
  off.readIce.mockClear()
  forgetIsolateIce()
  const offBurst = await coldIsolate(offEnv, 64)
  expect(off.readIce).toHaveBeenCalled()
  forgetIsolateIce()
  const onBurst = await coldIsolate(onEnv, 64)
  expect(on.readIce).toHaveBeenCalledTimes(1)
  offTimes.sort((a, b) => a - b)
  onTimes.sort((a, b) => a - b)
  console.log(JSON.stringify({
    msg: "C3 isolate-miss /v1/ice", doRttMs: DO_RTT_MS,
    offP50: pct(offTimes, 0.5), onP50: pct(onTimes, 0.5),
    burst64OffP50: pct(offBurst, 0.5), burst64OffP95: pct(offBurst, 0.95),
    burst64OnP50: pct(onBurst, 0.5), burst64OnP95: pct(onBurst, 0.95)
  }))

  // The same key still has a colo entry. Disabling the flag sends the request to the Durable Object.
  forgetIsolateIce()
  await coldIsolate({ ...onEnv, ICE_COLO_CACHE: undefined }, 1)
  expect(on.readIce).toHaveBeenCalledTimes(2)
})

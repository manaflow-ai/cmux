import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { beforeEach, describe, expect, it } from "vitest"
import type { Caller } from "../src/auth.ts"
import type { Env } from "../src/env.ts"
import { cachedUserTeams, forgetIsolateTeams, mayServeStale, MAX_STALE_OK_MS, MEMBER_TTL_MS, staleOkMs } from "../src/membership.ts"
import { StackUnavailable, TEAMS_FETCH_PLAN, userTeams, type TeamsFetchDeps } from "../src/stack.ts"
import worker from "../src/index.ts"
import { DEV_PROJECT, token } from "./helpers.ts"

// Team membership when Stack is slow, down or refusing (2026-12-10: 21 `/v1/me/macs` in a row answered 502
// `membership_unavailable` in a minute for one phone; the Worker's log said "This promise was created by a request
// that has since ended": the isolate cache kept the in-flight promise of a request that had been cancelled).

const caller = (userId: string): Caller => ({ userId, projectId: DEV_PROJECT, token: "t" })
/** An env that sends `userTeams` down its real path (retries, timeouts) instead of the test fixture. */
const prodLike = (extra: Partial<Env> = {}): Env => ({ ...(env as unknown as Env), ENVIRONMENT: "prod", ...extra })
const teamsBody = (ids: Array<string>) => new Response(JSON.stringify({ items: ids.map((id) => ({ id })) }), { status: 200, headers: { "content-type": "application/json" } })

/** A fake Stack: answers each call from `script` in order (the last entry repeats), on a virtual clock. */
const fakeStack = (script: Array<() => Response | Promise<Response>>) => {
  const clock = { now: 1_000_000 }
  const calls: Array<{ at: number; url: string; timeoutSet: boolean }> = []
  const sleeps: Array<number> = []
  const deps: TeamsFetchDeps = {
    fetcher: (async (input: RequestInfo | URL, init?: RequestInit) => {
      calls.push({ at: clock.now, url: String(input), timeoutSet: !!init?.signal })
      return script[Math.min(calls.length - 1, script.length - 1)]!()
    }) as typeof fetch,
    sleep: async (ms) => {
      sleeps.push(ms)
      clock.now += ms
    },
    now: () => clock.now,
    jitter: () => 0
  }
  return { deps, calls, sleeps, clock }
}
const timeout = () => Promise.reject(Object.assign(new Error("The operation was aborted due to timeout"), { name: "TimeoutError" }))
const reset = () => Promise.reject(new TypeError("Network connection lost."))

describe("userTeams: retries with backoff", () => {
  it("answers on the first try with no wait", async () => {
    const s = fakeStack([() => teamsBody(["a", "b"])])
    expect(await userTeams(prodLike(), caller("u1"), s.deps)).toEqual(["a", "b"])
    expect(s.calls.length).toBe(1)
    expect(s.calls[0]!.timeoutSet).toBe(true)
    expect(s.sleeps).toEqual([])
  })

  for (const [name, failure] of [["a 503", () => new Response("down", { status: 503 })], ["a 429", () => new Response("slow down", { status: 429 })], ["a timeout", timeout], ["a reset connection", reset], ["a body that is not JSON", () => new Response("<html>", { status: 200 })]] as const) {
    it(`tries again after ${name} and answers`, async () => {
      const s = fakeStack([failure, failure, () => teamsBody(["a"])])
      expect(await userTeams(prodLike(), caller("u1"), s.deps)).toEqual(["a"])
      expect(s.calls.length).toBe(3)
      expect(s.sleeps).toEqual([...TEAMS_FETCH_PLAN.backoffMs])
    })
  }

  it("gives up after its tries, saying what failed and never Stack's body", async () => {
    const s = fakeStack([() => new Response("secret body", { status: 502 })])
    const e = await userTeams(prodLike(), caller("u1"), s.deps).catch((x: unknown) => x)
    expect(e).toBeInstanceOf(StackUnavailable)
    expect(e).toMatchObject({ kind: "http_5xx", status: 502, attempts: TEAMS_FETCH_PLAN.attempts, transient: true })
    expect(String(e)).not.toContain("secret")
    expect(s.calls.length).toBe(TEAMS_FETCH_PLAN.attempts)
  })

  it("never retries a refusal (401, 403, 404): Stack answered", async () => {
    for (const status of [400, 401, 403, 404]) {
      const s = fakeStack([() => new Response("no", { status })])
      const e = await userTeams(prodLike(), caller("u1"), s.deps).catch((x: unknown) => x)
      expect(e).toMatchObject({ kind: "refused", status, attempts: 1, transient: false })
      expect(s.calls.length).toBe(1)
    }
  })

  it("stays within its budget when every try times out", async () => {
    const s = fakeStack([timeout])
    // Each try uses up its whole timeout on the virtual clock.
    const inner = s.deps.fetcher!
    s.deps.fetcher = (async (i: RequestInfo | URL, init?: RequestInit) => {
      s.clock.now += TEAMS_FETCH_PLAN.attemptTimeoutMs
      return inner(i, init)
    }) as typeof fetch
    const started = s.clock.now
    const e = await userTeams(prodLike(), caller("u1"), s.deps).catch((x: unknown) => x)
    expect(e).toMatchObject({ kind: "timeout" })
    expect(s.clock.now - started).toBeLessThanOrEqual(TEAMS_FETCH_PLAN.budgetMs + TEAMS_FETCH_PLAN.attemptTimeoutMs)
    // The whole plan is shorter than the single 10 s try it replaces.
    expect(TEAMS_FETCH_PLAN.budgetMs).toBeLessThan(10_000)
  })
})

describe("the rule for an old membership answer", () => {
  const down = new StackUnavailable("http_5xx", 503, 3, 900)
  const refused = new StackUnavailable("refused", 401, 1, 40)

  it("is off by default: nothing is served past the 60 s it was already trusted for", () => {
    expect(staleOkMs({})).toBe(0)
    expect(mayServeStale({}, down, 0, MEMBER_TTL_MS - 1)).toBe(true)
    expect(mayServeStale({}, down, 0, MEMBER_TTL_MS)).toBe(false)
  })

  it("when set, covers a Stack outage up to that long, capped at 30 min", () => {
    const on = { MEMBERSHIP_STALE_OK_MS: "600000" }
    expect(mayServeStale(on, down, 0, MEMBER_TTL_MS + 599_999)).toBe(true)
    expect(mayServeStale(on, down, 0, MEMBER_TTL_MS + 600_000)).toBe(false)
    expect(staleOkMs({ MEMBERSHIP_STALE_OK_MS: "999999999" })).toBe(MAX_STALE_OK_MS)
    for (const junk of ["-5", "abc", "", "NaN"]) expect(staleOkMs({ MEMBERSHIP_STALE_OK_MS: junk })).toBe(0)
  })

  it("never covers a refusal or an error that is not Stack being unavailable", () => {
    const on = { MEMBERSHIP_STALE_OK_MS: "600000" }
    expect(mayServeStale(on, refused, 0, 1)).toBe(false)
    expect(mayServeStale(on, new Error("bug"), 0, 1)).toBe(false)
  })
})

describe("cachedUserTeams (the /v1/me/macs cache)", () => {
  beforeEach(() => forgetIsolateTeams())
  const down = async () => {
    throw new StackUnavailable("timeout", null, 3, 9000)
  }

  it("serves Stack's answer for a minute, then asks again", async () => {
    let now = 0
    let asks = 0
    const load = async () => [`t${++asks}`]
    expect(await cachedUserTeams(prodLike(), caller("c1"), load, () => now)).toEqual(["t1"])
    now = MEMBER_TTL_MS - 1
    expect(await cachedUserTeams(prodLike(), caller("c1"), load, () => now)).toEqual(["t1"])
    now = MEMBER_TTL_MS
    expect(await cachedUserTeams(prodLike(), caller("c1"), load, () => now)).toEqual(["t2"])
    expect(asks).toBe(2)
  })

  it("an unknown user gets no answer while Stack is down, whatever the setting", async () => {
    const e = await cachedUserTeams(prodLike({ MEMBERSHIP_STALE_OK_MS: "1800000" }), caller("never-seen"), down).catch((x: unknown) => x)
    expect(e).toBeInstanceOf(StackUnavailable)
  })

  it("by default an answer older than a minute is not served while Stack is down", async () => {
    let now = 0
    await cachedUserTeams(prodLike(), caller("c2"), async () => ["team"], () => now)
    now = MEMBER_TTL_MS + 1
    await expect(cachedUserTeams(prodLike(), caller("c2"), down, () => now)).rejects.toBeInstanceOf(StackUnavailable)
  })

  it("with MEMBERSHIP_STALE_OK_MS set, the last answer stands in while Stack is down, and no longer", async () => {
    const e = prodLike({ MEMBERSHIP_STALE_OK_MS: "600000" })
    let now = 0
    await cachedUserTeams(e, caller("c3"), async () => ["team"], () => now)
    now = MEMBER_TTL_MS + 300_000
    expect(await cachedUserTeams(e, caller("c3"), down, () => now)).toEqual(["team"])
    // Another user's answer never stands in.
    await expect(cachedUserTeams(e, caller("c3-other"), down, () => now)).rejects.toBeInstanceOf(StackUnavailable)
    // A refusal is never covered.
    await expect(cachedUserTeams(e, caller("c3"), async () => { throw new StackUnavailable("refused", 401, 1, 30) }, () => now)).rejects.toMatchObject({ kind: "refused" })
    now = MEMBER_TTL_MS + 600_000
    await expect(cachedUserTeams(e, caller("c3"), down, () => now)).rejects.toBeInstanceOf(StackUnavailable)
  })

  it("a failed look leaves nothing behind: the next one asks Stack again and gets its answer", async () => {
    await expect(cachedUserTeams(prodLike(), caller("c4"), down)).rejects.toBeInstanceOf(StackUnavailable)
    expect(await cachedUserTeams(prodLike(), caller("c4"), async () => ["back"])).toEqual(["back"])
  })
})

describe("GET /v1/me/macs when the first request is cancelled mid-lookup", () => {
  beforeEach(() => forgetIsolateTeams())

  // The production failure: request A starts the Stack lookup and its client goes away; request B, a moment later,
  // found A's promise in the cache and failed with "This promise was created by a request that has since ended".
  // Each request now does its own lookup, so B answers whatever became of A. This pins the route's shape only: the
  // runtime error itself needs a slow upstream and a real cancelled request, which scripts/fault-proof runs on
  // workerd against the code before and after (it fails before, passes after).
  it("a second look answers 200 after the first one's request ended early", async () => {
    const owner = "cancelled-first"
    const team = "team-cancelled"
    const e = { ...(env as unknown as Env), STACK_TEST_TEAMS: JSON.stringify({ [owner]: [team] }) }
    const t = await token(owner)
    const first = createExecutionContext()
    const aborted = new AbortController()
    const a = worker.fetch(new Request("https://api.test/v1/me/macs", { headers: { authorization: `Bearer ${t}` }, signal: aborted.signal }), e, first)
    aborted.abort()
    await a.catch(() => {})
    await waitOnExecutionContext(first)
    const second = createExecutionContext()
    const b = await worker.fetch(new Request("https://api.test/v1/me/macs", { headers: { authorization: `Bearer ${t}` } }), e, second)
    await waitOnExecutionContext(second)
    expect(b.status).toBe(200)
    expect(((await b.json()) as { macs: Array<unknown> }).macs).toEqual([])
  })
})

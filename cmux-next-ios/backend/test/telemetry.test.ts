import { env } from "cloudflare:workers"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { Env } from "../src/env.ts"
import handler from "../src/index.ts"
import { CATALOGS, compileCatalog, datasetFor, flattenRecord, HISTOGRAM_BOUNDS_V1, histogramQuantile, LIMITS, parseBatch, RESERVED_KEYS, telemetrySwitch, timelineEnabled } from "../src/telemetry.ts"
import { call, token } from "./helpers.ts"

const PATH = "/v1/diagnostics/telemetry"
const AXIOM_URL = "https://api.axiom.co/v1/datasets/cmux-ios-telemetry-preview/ingest"

// MARK: Fixtures, generated from the catalogs on disk (vitest.config.ts), so a catalog change moves these tests.

type Spec = { type: "code" | "number" | "flag" | "histogram"; values?: Array<string>; max?: number }
type CatalogFile = { kind: string; fields: Record<string, Spec> }
const testEnv = env as unknown as Env
const files = JSON.parse(testEnv.TEST_TELEMETRY_CATALOGS!) as Record<string, CatalogFile>
const catalogs = Object.values(files)
const HISTOGRAM = { version: 1, counts: [1, 0, 2, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 4], max: 45_000 }

/** A valid wire value for the field: the last allowed code, a number at its max, a flag, a histogram. */
const valid = (spec: Spec): unknown => {
  switch (spec.type) {
    case "code":
      return { code: spec.values?.at(-1) ?? "sample_code" }
    case "number":
      return spec.max ?? 123
    case "flag":
      return true
    case "histogram":
      return { histogram: HISTOGRAM }
  }
}
const fieldsOf = (c: CatalogFile) => Object.fromEntries(Object.entries(c.fields).map(([k, s]) => [k, valid(s)]))
const record = (c: CatalogFile, over: Record<string, unknown> = {}) => ({
  id: crypto.randomUUID(),
  kind: c.kind,
  at: "2026-12-04T10:00:00.000Z",
  window_ms: 900_000,
  fields: fieldsOf(c),
  ...over
})
const clientBlock = (over: Record<string, unknown> = {}) => ({
  install_id: crypto.randomUUID(),
  session_id: crypto.randomUUID(),
  channel: "production",
  app_version: "1.2.0",
  build: "450",
  config: "TestFlight",
  simulator: false,
  model: "iPhone17,4",
  os: "27.2",
  ...over
})
const batch = (records: Array<unknown>, client = clientBlock()) => ({ version: 1, client, records })
const launchCatalog = files["launch.json"]!
const connection = files["connection_window.json"]!
const appExit = files["app_exit.json"]!
const latency = files["latency_window.json"]!

// MARK: Harness: the Worker's own fetch with an env we control, and a fake Axiom.

const post = async (body: unknown, o: { tok?: string; env?: Record<string, unknown>; ip?: string; raw?: string } = {}) => {
  const pending: Array<Promise<unknown>> = []
  const ctx = { waitUntil: (p: Promise<unknown>) => void pending.push(p), passThroughOnException() {} } as unknown as ExecutionContext
  const req = new Request(`https://api.test${PATH}`, {
    method: "POST",
    headers: { "content-type": "application/json", ...(o.tok ? { authorization: `Bearer ${o.tok}` } : {}), ...(o.ip ? { "cf-connecting-ip": o.ip } : {}) },
    body: o.raw ?? JSON.stringify(body)
  })
  const res = await handler.fetch(req, { ...testEnv, AXIOM_TOKEN: "test-axiom-token", ...o.env } as Env, ctx)
  await Promise.all(pending)
  return { status: res.status, json: (await res.json()) as any }
}

type AxiomCall = { url: string; init: RequestInit; events: Array<Record<string, any>> }
const fakeAxiom = (answer: (call: AxiomCall) => Response | Promise<Response> = () => new Response("{}", { status: 200 })) => {
  const calls: Array<AxiomCall> = []
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const c = { url: String(input), init: init ?? {}, events: JSON.parse(String(init?.body ?? "[]")) }
    calls.push(c)
    return answer(c)
  })
  return calls
}
afterEach(() => vi.restoreAllMocks())

// MARK: The catalogs

describe("catalogs", () => {
  it("lists every file in contract/telemetry, named for its kind, and every Swift record kind", () => {
    expect(Object.keys(files).length).toBeGreaterThan(0)
    for (const [name, c] of Object.entries(files)) {
      expect(name, "file name is the kind").toBe(`${c.kind}.json`)
      expect(CATALOGS.has(c.kind), `${c.kind} is imported in src/telemetry.ts CATALOGS`).toBe(true)
    }
    expect([...CATALOGS.keys()].sort()).toEqual(catalogs.map((c) => c.kind).sort())
    expect(JSON.parse(testEnv.TEST_SWIFT_TELEMETRY_KINDS!).sort()).toEqual([...CATALOGS.keys()].sort())
  })

  it("uses the Swift histogram bounds", () => {
    expect(HISTOGRAM_BOUNDS_V1).toEqual(JSON.parse(testEnv.TEST_SWIFT_HISTOGRAM_BOUNDS!))
  })

  it("refuses a malformed catalog when it is loaded", () => {
    expect(() => compileCatalog({ kind: "x", fields: { a: { type: "text" } } })).toThrow()
    expect(() => compileCatalog({ kind: "x", fields: { a: { type: "number", max: "9" } } })).toThrow()
    expect(() => compileCatalog({ kind: "x", fields: { a: { type: "code", values: [1] } } })).toThrow()
    expect(() => compileCatalog({ kind: "X", fields: {} })).toThrow()
  })
})

// MARK: The verbose session timeline

describe("the session timeline is for verified manaflow.ai accounts only", () => {
  const timeline = files["timeline_event.json"]!
  const grant = async (sub?: string, envOver: Record<string, unknown> = {}) => {
    const ctx = { waitUntil() {}, passThroughOnException() {} } as unknown as ExecutionContext
    const req = new Request("https://api.test/v1/diagnostics/timeline", { headers: sub ? { authorization: `Bearer ${await token(sub)}` } : {} })
    const res = await handler.fetch(req, { ...testEnv, ...envOver } as Env, ctx)
    return { status: res.status, json: (await res.json()) as any }
  }

  it("grants a verified manaflow.ai person and no one else", async () => {
    expect(await grant("tina")).toMatchObject({ status: 200, json: { granted: true } })
    // Unverified, a look-alike, a prefix, another company, another team domain, a subdomain, agents and services.
    const refused: Record<string, string> = { una: "unverified", look: "not_manaflow", pre: "not_manaflow", out: "not_manaflow", ted: "not_manaflow", tom: "not_manaflow", sub: "not_manaflow", agent: "agent_account", alice: "not_manaflow" }
    for (const [sub, why] of Object.entries(refused)) expect(await grant(sub), sub).toMatchObject({ status: 200, json: { granted: false, why } })
    expect((await grant()).status).toBe(401)
  })

  it("is off in production unless TIMELINE_ENABLED says true, and off wherever telemetry is off", async () => {
    expect(timelineEnabled({ ENVIRONMENT: "prod", TIMELINE_ENABLED: undefined, TELEMETRY_ENABLED: "true" })).toBe(false)
    expect(timelineEnabled({ ENVIRONMENT: "prod", TIMELINE_ENABLED: "true", TELEMETRY_ENABLED: "true" })).toBe(true)
    expect(timelineEnabled({ ENVIRONMENT: "dev", TIMELINE_ENABLED: undefined, TELEMETRY_ENABLED: "true" })).toBe(true)
    expect(timelineEnabled({ ENVIRONMENT: "dev", TIMELINE_ENABLED: "false", TELEMETRY_ENABLED: "true" })).toBe(false)
    expect(timelineEnabled({ ENVIRONMENT: "dev", TIMELINE_ENABLED: "true", TELEMETRY_ENABLED: "false" })).toBe(false)
    expect(await grant("tina", { TIMELINE_ENABLED: "false" })).toMatchObject({ status: 200, json: { granted: false, why: "disabled" } })
    for (const [name, deployed] of Object.entries(JSON.parse(testEnv.TEST_DEPLOYED_BINDINGS!) as Record<string, { vars: Record<string, string> }>)) {
      // Production's value is a decision, written out: "true" since 2026-12-11 (Aziz), "false" to turn it off. Never unset,
      // never another word, so a change to it is a visible line in wrangler.jsonc and fails here until this says the same.
      if (deployed.vars.ENVIRONMENT === "prod") expect(deployed.vars.TIMELINE_ENABLED, `${name} states the timeline switch`).toBe("true")
    }
  })

  it("exports a granted account's events with its user id, and refuses everyone else's whatever the body claims", async () => {
    const calls = fakeAxiom()
    const ok = await post(batch([record(timeline)]), { tok: await token("tina") })
    expect(ok).toMatchObject({ status: 202, json: { accepted: 1, rejected: [] } })
    expect(calls[0]!.events[0]).toMatchObject({ kind: "timeline_event", user_id: "tina", side: "mac" })
    for (const sub of ["out", "una", "look", "pre", "ted", "sub", "agent", undefined]) {
      calls.length = 0
      const mine = record(timeline, { audience: "team", user_id: "tina" })
      const r = await post(batch([mine, record(launchCatalog)]), sub ? { tok: await token(sub) } : {})
      expect(r, String(sub)).toMatchObject({ status: 202, json: { accepted: 1, rejected: [{ id: mine.id, reason: "not_allowed" }] } })
      // The launch record still lands; the timeline event never reaches Axiom.
      expect(calls.flatMap((c) => c.events).map((e) => e.kind), String(sub)).toEqual(["launch"])
    }
    calls.length = 0
    const off = await post(batch([record(timeline)]), { tok: await token("tina"), env: { TIMELINE_ENABLED: "false" } })
    expect(off).toMatchObject({ status: 202, json: { accepted: 0, rejected: [{ reason: "not_allowed" }] } })
    expect(calls).toHaveLength(0)
  })

  it("holds no field that can carry text: words, numbers and flags only", () => {
    for (const [key, spec] of Object.entries(timeline.fields)) expect(["code", "number", "flag"], key).toContain(spec.type)
    for (const banned of ["title", "name_text", "path_text", "cwd", "directory", "workspace", "workspace_name", "text", "message", "detail", "email", "token", "url", "host", "ip"]) expect(timeline.fields).not.toHaveProperty(banned)
    // A word is one short token (the route's CODE rule): a sentence, a path or an address is refused, record and all.
    for (const text of ["My Workspace", "/Users/me/project", "me@example.com", "10.0.0.7", "a".repeat(41)]) {
      const r = parseBatch(batch([record(timeline, { fields: { area: { code: "link" }, name: { code: "up" }, reason: { code: text } } })]), LIMITS.signedIn)
      expect(r.rejected.map((x) => x.reason), text).toEqual(["bad_code"])
    }
  })
})

// MARK: Validation, per record

describe("a record is checked against its catalog", () => {
  for (const c of catalogs) {
    it(`accepts the valid sample of ${c.kind}`, async () => {
      const calls = fakeAxiom()
      // The verbose timeline is accepted from a verified manaflow.ai account only (below); the rest from anyone.
      const r = await post(batch([record(c)]), c.kind === "timeline_event" ? { tok: await token("tina") } : {})
      expect(r).toMatchObject({ status: 202, json: { accepted: 1, rejected: [] } })
      expect(calls).toHaveLength(1)
      expect(calls[0]!.events[0]).toMatchObject({ kind: c.kind })
    })
  }

  it("rejects an unknown kind, an unknown key, and a bad id, time or window, each with a coarse reason", async () => {
    fakeAxiom()
    const good = record(launchCatalog)
    const r = await post(
      batch([
        record(launchCatalog, { kind: "screen_content" }),
        record(launchCatalog, { fields: { ...fieldsOf(launchCatalog), typed_text: 1 } }),
        record(launchCatalog, { id: "not-a-uuid" }),
        record(launchCatalog, { at: "yesterday" }),
        record(launchCatalog, { window_ms: -5 }),
        record(launchCatalog, { fields: [] }),
        "not a record",
        good
      ])
    )
    expect(r.status).toBe(202)
    expect(r.json.accepted).toBe(1)
    expect(r.json.rejected.map((x: any) => x.reason)).toEqual(["unknown_kind", "unknown_field", "bad_id", "bad_time", "bad_window", "bad_fields", "bad_record"])
    expect(r.json.rejected[0].id).toMatch(/^[0-9a-f-]{36}$/)
    expect(r.json.rejected[2].id).toBeNull()
  })

  for (const c of catalogs) {
    for (const [key, spec] of Object.entries(c.fields)) {
      const bad = (value: unknown, reason: string, what: string) =>
        it(`${c.kind}.${key}: ${what} is rejected as ${reason}`, async () => {
          fakeAxiom()
          const r = await post(batch([record(c, { fields: { ...fieldsOf(c), [key]: value } })]))
          expect(r).toMatchObject({ status: 202, json: { accepted: 0, rejected: [{ reason }] } })
        })
      if (spec.type === "code") {
        bad({ code: "could not connect to 10.0.0.2" }, "bad_code", "text where a code is required")
        bad({ code: "UPPER" }, "bad_code", "a code that is not lower case")
        bad({ code: "a".repeat(41) }, "bad_code", "a code over 40 characters")
        bad("plain", "bad_field_type", "a bare string")
        if (spec.values) bad({ code: "not_in_the_catalog" }, "bad_code", "a value outside values")
      }
      if (spec.type === "number") {
        bad("12", "bad_field_type", "a number sent as a string")
        bad(-1, "out_of_range", "a negative number")
        if (spec.max !== undefined) bad(spec.max + 1, "out_of_range", "a number above max")
      }
      if (spec.type === "flag") bad(1, "bad_field_type", "a number where a flag is required")
      if (spec.type === "histogram") {
        bad({ histogram: { ...HISTOGRAM, version: 2 } }, "bad_histogram", "histogram version 2")
        bad({ histogram: { ...HISTOGRAM, counts: HISTOGRAM.counts.slice(1) } }, "bad_histogram", "14 counts")
        bad({ histogram: { ...HISTOGRAM, counts: [...HISTOGRAM.counts.slice(1), -1] } }, "bad_histogram", "a negative count")
        bad({ histogram: { ...HISTOGRAM, counts: [...HISTOGRAM.counts.slice(1), 1.5] } }, "bad_histogram", "a fractional count")
        bad({ histogram: { ...HISTOGRAM, max: -1 } }, "bad_histogram", "a negative max")
        bad({ histogram: HISTOGRAM, extra: 1 }, "bad_field_type", "extra keys beside the histogram")
        bad(5, "bad_field_type", "a bare number")
      }
    }
  }

  // What a link to a Mac measured about itself (docs/OBSERVABILITY.md, "What the link lane feeds it").
  const LINK_COUNTS = [
    "probe_count",
    "probe_late_count",
    "probe_lane_count",
    "repair_on_count",
    "repair_rebuilt_count",
    "held_ms",
    "held_bytes",
    "peak_up_bytes",
    "peak_down_bytes",
    "drop_count",
    "drop_busy_count",
    "drop_probe_count"
  ]
  const linkContext = { transport: { code: "wireguard" }, path: { code: "relay" }, network: { code: "cellular" }, app_foreground: true }

  it("accepts a link's own counts as a link_quality record, each bounded by the catalog", async () => {
    for (const key of LINK_COUNTS) expect(latency.fields[key], key).toMatchObject({ type: "number", max: expect.any(Number) })
    expect(latency.fields.surface!.values).toContain("link_quality")
    const calls = fakeAxiom()
    const counts = Object.fromEntries(LINK_COUNTS.map((key, i) => [key, i + 1]))
    const quality = record(latency, { fields: { surface: { code: "link_quality" }, op: { code: "link" }, ...linkContext, ...counts } })
    // The two new durations ride the surface and keys every Worker since telemetry-v1 knows: only their op is new.
    const durations = ["path_change", "busy"].map((op) =>
      record(latency, { fields: { surface: { code: "link_rtt" }, op: { code: op }, ...linkContext, latency_ms: { histogram: HISTOGRAM }, count: 12, ok_count: 10, fail_count: 0, timeout_count: 2 } })
    )
    const r = await post(batch([quality, ...durations]))
    expect(r.json).toMatchObject({ accepted: 3, rejected: [] })
    const [event, moved] = calls[0]!.events
    expect(event).toMatchObject({ kind: "latency_window", surface: "link_quality", op: "link", transport: "wireguard", path: "relay", network: "cellular", ...counts, build: "450", app_version: "1.2.0", config: "TestFlight" })
    expect(event).not.toHaveProperty("latency_ms")
    expect(moved).toMatchObject({ surface: "link_rtt", op: "path_change", timeout_count: 2, latency_ms_count: 10, latency_ms_p50: 50 })
  })

  it("refuses a link_quality record with a count above its bound or a key the catalog does not list, and keeps the rest of the batch", async () => {
    fakeAxiom()
    const base = { surface: { code: "link_quality" }, op: { code: "link" }, ...linkContext }
    const good = record(latency, { fields: { ...base, drop_count: 1, drop_busy_count: 1 } })
    const r = await post(
      batch([
        record(latency, { fields: { ...base, held_ms: 86_400_001 } }),
        record(latency, { fields: { ...base, probe_count: -1 } }),
        record(latency, { fields: { ...base, peak_up_bytes: "fast" } }),
        record(latency, { fields: { ...base, mac_name: { code: "studio" } } }),
        good
      ])
    )
    expect(r.json.accepted).toBe(1)
    expect(r.json.rejected.map((x: any) => x.reason)).toEqual(["out_of_range", "out_of_range", "bad_field_type", "unknown_field"])
  })

  it("a Worker built before the link counts refuses that record alone: the durations and every other record still land", () => {
    // The rollout order in docs/OBSERVABILITY.md: a phone that knows the new keys can reach a Worker that does not.
    const older = structuredClone(latency)
    for (const key of LINK_COUNTS) delete older.fields[key]
    older.fields.surface!.values = older.fields.surface!.values!.filter((v) => v !== "link_quality")
    const before = compileCatalog(older)
    expect(before.fields.get("surface")).toMatchObject({ type: "code" })
    expect((before.fields.get("surface") as { values: ReadonlySet<string> }).values.has("link_quality")).toBe(false)
    expect(before.fields.has("drop_count")).toBe(false)
    // An op is a free code in both, so `link_rtt` with op `path_change` or `busy` needs no catalog change.
    expect(before.fields.get("op")).toEqual({ type: "code" })
    expect((before.fields.get("surface") as { values: ReadonlySet<string> }).values.has("link_rtt")).toBe(true)
  })

  it("accepts a partly filled record and one without a window", async () => {
    fakeAxiom()
    const r = await post(batch([record(connection, { fields: { up_ms: 5 } }), record(launchCatalog, { window_ms: undefined, fields: {} })]))
    expect(r.json).toMatchObject({ accepted: 2, rejected: [] })
  })

  it("accepts part of a mixed batch and exports only that part", async () => {
    const calls = fakeAxiom()
    const keep = [record(launchCatalog), record(connection)]
    const r = await post(batch([keep[0], record(connection, { fields: { up_ms: "lots" } }), keep[1], record(appExit, { kind: "nope" })]))
    expect(r.json).toMatchObject({ accepted: 2 })
    expect(r.json.rejected).toHaveLength(2)
    expect(calls[0]!.events.map((e) => e.record_id)).toEqual(keep.map((k) => k.id))
  })
})

// MARK: Validation, the envelope

describe("the envelope", () => {
  it("refuses a whole batch that is not version 1 with a valid client block", async () => {
    fakeAxiom()
    const r = [record(launchCatalog)]
    for (const body of [
      { ...batch(r), version: 2 },
      { client: clientBlock(), records: r },
      batch(r, clientBlock({ install_id: "nope" }) as any),
      batch(r, clientBlock({ channel: "beta" }) as any),
      batch(r, clientBlock({ simulator: "no" }) as any),
      batch(r, clientBlock({ model: "an iPhone belonging to Sam" }) as any),
      { version: 1, client: clientBlock(), records: "x" },
      []
    ])
      expect((await post(body)).status, JSON.stringify(body).slice(0, 80)).toBe(400)
    expect((await post(null, { raw: "{not json" })).status).toBe(400)
  })

  it("answers 202 with nothing accepted for an empty batch", async () => {
    expect(await post(batch([]))).toMatchObject({ status: 202, json: { accepted: 0, rejected: [] } })
  })

  it("takes 100 records and 64 KB when signed in; refuses more with 413", async () => {
    fakeAxiom()
    const tok = await token("alice")
    const hundred = Array.from({ length: LIMITS.signedIn.records }, () => record(launchCatalog))
    expect(await post(batch(hundred), { tok })).toMatchObject({ status: 202, json: { accepted: 100 } })
    expect(await post(batch([...hundred, record(launchCatalog)]), { tok })).toMatchObject({ status: 413, json: { error: { code: "too_many_records" } } })
    const fat = { ...batch([record(launchCatalog)]), pad: "x".repeat(LIMITS.signedIn.bytes) }
    expect(await post(fat, { tok })).toMatchObject({ status: 413, json: { error: { code: "payload_too_large" } } })
  })

  it("takes only 20 records and 8 KB without a bearer", async () => {
    fakeAxiom()
    const twenty = Array.from({ length: LIMITS.anonymous.records }, () => record(launchCatalog))
    expect(await post(batch(twenty))).toMatchObject({ status: 202, json: { accepted: 20 } })
    expect(await post(batch([...twenty, record(launchCatalog)]))).toMatchObject({ status: 413, json: { error: { code: "too_many_records" } } })
    const fat = { ...batch([record(launchCatalog)]), pad: "x".repeat(LIMITS.anonymous.bytes) }
    expect(await post(fat)).toMatchObject({ status: 413, json: { error: { code: "payload_too_large" } } })
    // The same bytes are fine with a bearer: the small cap is the anonymous one.
    expect((await post(fat, { tok: await token("alice") })).status).toBe(202)
  })

  it("refuses a bearer that does not verify instead of treating the batch as anonymous", async () => {
    expect(await post(batch([record(launchCatalog)]), { tok: "not-a-jwt" })).toMatchObject({ status: 401 })
    expect((await post(batch([record(launchCatalog)]), { tok: await token("alice", { anonymous: true }) })).status).toBe(401)
  })

  it("parseBatch drops a repeated id inside one batch", () => {
    const r = record(launchCatalog)
    const parsed = parseBatch(batch([r, { ...r }]), { records: 100 })
    expect(parsed.records).toHaveLength(1)
    expect(parsed.duplicates).toBe(1)
  })
})

// MARK: Rate limits

describe("rate limits", () => {
  const limiter = (ok: (key: string) => boolean) => {
    const keys: Array<string> = []
    return { keys, binding: { limit: async ({ key }: { key: string }) => (keys.push(key), { success: ok(key) }) } as unknown as RateLimit }
  }

  it("limits an anonymous batch per IP before reading it, and per install id", async () => {
    fakeAxiom()
    const ip = limiter((k) => !k.endsWith("9.9.9.9"))
    const install = limiter(() => true)
    const o = { env: { TELEMETRY_IP_LIMIT: ip.binding, TELEMETRY_LIMIT: install.binding } }
    const first = await post(null, { ...o, ip: "9.9.9.9", raw: "{not even json" })
    expect(first).toMatchObject({ status: 429, json: { error: { code: "rate_limited" } } })
    expect(install.keys).toEqual([])
    const body = batch([record(launchCatalog)])
    expect((await post(body, { ...o, ip: "1.2.3.4" })).status).toBe(202)
    expect(ip.keys).toContain("ip:1.2.3.4")
    expect(install.keys).toEqual([`install:${body.client.install_id}`])
    const tight = limiter(() => false)
    expect((await post(body, { env: { TELEMETRY_LIMIT: tight.binding } })).status).toBe(429)
  })

  it("limits a signed-in batch per install id and per user, never per IP", async () => {
    fakeAxiom()
    const ip = limiter(() => false)
    const install = limiter(() => true)
    const body = batch([record(launchCatalog)])
    const r = await post(body, { tok: await token("alice"), env: { TELEMETRY_IP_LIMIT: ip.binding, TELEMETRY_LIMIT: install.binding } })
    expect(r.status).toBe(202)
    expect(ip.keys).toEqual([])
    expect(install.keys).toEqual([`install:${body.client.install_id}`, "user:alice"])
    const byUser = limiter((k) => !k.startsWith("user:"))
    expect((await post(body, { tok: await token("alice"), env: { TELEMETRY_LIMIT: byUser.binding } })).status).toBe(429)
  })

  it("declares the bindings in each deployed environment, with namespace ids no environment shares", () => {
    const deployed = JSON.parse(testEnv.TEST_DEPLOYED_BINDINGS!) as Record<string, { ratelimits: Array<{ name: string; namespace_id: string }>; durableObjects: Array<string>; migrations: Array<string>; vars: Record<string, string> }>
    const ids = Object.values(deployed).flatMap((d) => d.ratelimits.map((r) => r.namespace_id))
    expect(new Set(ids).size, "every rate limit namespace id is unique across dev and prod").toBe(ids.length)
    for (const [name, d] of Object.entries(deployed)) {
      const names = d.ratelimits.map((r) => r.name)
      expect(names, name).toEqual(expect.arrayContaining(["TELEMETRY_LIMIT", "TELEMETRY_IP_LIMIT"]))
      expect(d.durableObjects, name).toContain("TELEMETRY_DEDUPE")
      expect(d.migrations, name).toContain("v6")
      expect(d.vars.AXIOM_DATASET, name).toBe(name === "prod" ? "cmux-ios-telemetry-prod" : "cmux-ios-telemetry-preview")
      expect(datasetFor({ ENVIRONMENT: d.vars.ENVIRONMENT! })).toBe(d.vars.AXIOM_DATASET)
      expect(d.vars.TELEMETRY_ENABLED, name).toBe("true")
    }
  })
})

// MARK: Audience

describe("audience comes from the verified email, never the body", () => {
  const exported = async (sub: string, over: Record<string, unknown> = {}, extra: Record<string, unknown> = {}) => {
    const calls = fakeAxiom()
    const r = await post(batch([record(launchCatalog, extra)], clientBlock(over)), { tok: await token(sub) })
    expect(r.status).toBe(202)
    return calls[0]!.events[0]!
  }

  it("gives a verified team account the team audience and its user id", async () => {
    expect(await exported("tina")).toMatchObject({ audience: "team", user_id: "tina", auth: "bearer" })
    expect(await exported("sub")).toMatchObject({ audience: "team", user_id: "sub" })
  })

  it("gives agents, simulators and Debug builds of a team account the test audience", async () => {
    expect(await exported("agent")).toMatchObject({ audience: "test", user_id: "agent" })
    expect(await exported("tina", { simulator: true })).toMatchObject({ audience: "test" })
    expect(await exported("tina", { config: "Debug" })).toMatchObject({ audience: "test" })
  })

  it("gives everyone else no audience and no user id", async () => {
    for (const sub of ["out", "una", "look", "pre", "alice"]) {
      const event = await exported(sub)
      expect(event, sub).not.toHaveProperty("audience")
      expect(event, sub).not.toHaveProperty("user_id")
      expect(event.auth).toBe("bearer")
    }
  })

  it("ignores an audience or user id the body claims, signed in or not", async () => {
    const claim = { audience: "team", user_id: "tina", received_at: "2020-01-01T00:00:00Z", environment: "prod", source: "server" }
    const signedIn = await exported("out", claim, claim)
    const calls = fakeAxiom()
    await post(batch([record(launchCatalog, claim)], clientBlock(claim)))
    for (const event of [signedIn, calls[0]!.events[0]!]) {
      expect(event).not.toHaveProperty("audience")
      expect(event).not.toHaveProperty("user_id")
      expect(event).toMatchObject({ source: "client", environment: testEnv.ENVIRONMENT })
      expect(event.received_at).not.toBe("2020-01-01T00:00:00Z")
    }
    expect(calls[0]!.events[0]).toMatchObject({ auth: "anonymous" })
  })

  it("answers 502 when Stack cannot be asked, so the phone retries and nothing is attributed wrongly", async () => {
    const calls = fakeAxiom()
    const r = await post(batch([record(launchCatalog)]), { tok: await token("zed"), env: { STACK_TEST_EMAILS: "{broken" } })
    expect(r).toMatchObject({ status: 502, json: { error: { code: "user_unavailable" } } })
    expect(calls).toHaveLength(0)
  })
})

// MARK: Dedupe

describe("retries never double count", () => {
  it("exports a record id once, however often the batch is sent", async () => {
    const calls = fakeAxiom()
    const body = batch([record(launchCatalog), record(connection)])
    expect(await post(body)).toMatchObject({ status: 202, json: { accepted: 2 } })
    const again = await post(body)
    expect(again).toMatchObject({ status: 202, json: { accepted: 2, duplicates: 2 } })
    expect(calls).toHaveLength(1)
    const added = record(appExit)
    expect(await post({ ...body, records: [...body.records, added] })).toMatchObject({ json: { accepted: 3, duplicates: 2 } })
    expect(calls).toHaveLength(2)
    expect(calls[1]!.events.map((e) => e.record_id)).toEqual([added.id])
  })

  it("does not carry ids between installs", async () => {
    const calls = fakeAxiom()
    const r = record(launchCatalog)
    await post(batch([r]))
    await post(batch([r]))
    expect(calls).toHaveLength(2)
  })

  it("exports one copy of an id repeated inside a batch", async () => {
    const calls = fakeAxiom()
    const r = record(launchCatalog)
    await post(batch([r, { ...r }]))
    expect(calls[0]!.events).toHaveLength(1)
  })

  it("answers 503 and exports nothing when the dedupe store fails, so the retry is safe", async () => {
    const calls = fakeAxiom()
    const broken = { get: () => ({ claim: async () => Promise.reject(new Error("down")) }), idFromName: (n: string) => n }
    const r = await post(batch([record(launchCatalog)]), { env: { TELEMETRY_DEDUPE: broken } })
    expect(r).toMatchObject({ status: 503, json: { error: { code: "dedupe_unavailable" } } })
    expect(calls).toHaveLength(0)
  })
})

// MARK: Export

describe("the Axiom export", () => {
  const anon = (records: Array<unknown>, client = clientBlock()) => batch(records, client)

  it("posts to the dataset of the backend environment with the Worker secret", async () => {
    const calls = fakeAxiom()
    await post(anon([record(launchCatalog)]), { env: { ENVIRONMENT: "prod", AXIOM_DATASET: undefined } })
    await post(anon([record(launchCatalog)]), { env: { ENVIRONMENT: "dev", AXIOM_DATASET: undefined } })
    await post(anon([record(launchCatalog)]), { env: { AXIOM_DATASET: undefined } })
    await post(anon([record(launchCatalog)]), { env: { AXIOM_DATASET: "cmux-ios-telemetry-custom" } })
    expect(calls.map((c) => c.url)).toEqual([
      "https://api.axiom.co/v1/datasets/cmux-ios-telemetry-prod/ingest",
      AXIOM_URL,
      AXIOM_URL,
      "https://api.axiom.co/v1/datasets/cmux-ios-telemetry-custom/ingest"
    ])
    expect(calls[0]!.init).toMatchObject({ method: "POST", headers: { authorization: "Bearer test-axiom-token", "content-type": "application/json" } })
  })

  it("derives the dataset from ENVIRONMENT, and the deployed config binds the matching var", () => {
    expect(datasetFor({ ENVIRONMENT: "prod" })).toBe("cmux-ios-telemetry-prod")
    for (const e of ["dev", "local", "test", "", "production"]) expect(datasetFor({ ENVIRONMENT: e })).toBe("cmux-ios-telemetry-preview")
    expect(datasetFor({ ENVIRONMENT: "prod", AXIOM_DATASET: "bad name/../x" })).toBe("cmux-ios-telemetry-prod")
  })

  it("flattens a record into one event", async () => {
    const calls = fakeAxiom()
    const client = clientBlock({ channel: "nightly", config: "AppStore", simulator: false })
    const r = record(connection)
    const before = Date.now()
    await post(anon([r], client), { tok: await token("tina") })
    const after = Date.now()
    const e = calls[0]!.events[0]!
    expect(e).toMatchObject({
      kind: "connection_window",
      record_id: r.id,
      at: "2026-12-04T10:00:00.000Z",
      window_ms: 900_000,
      install_id: client.install_id,
      session_id: client.session_id,
      client_channel: "nightly",
      app_version: "1.2.0",
      build: "450",
      config: "AppStore",
      simulator: false,
      device_model: "iPhone17,4",
      os_version: "27.2",
      audience: "team",
      user_id: "tina",
      api_version: testEnv.API_VERSION,
      environment: testEnv.ENVIRONMENT,
      source: "client",
      auth: "bearer"
    })
    expect(e._time).toBe(e.received_at)
    expect(Date.parse(e.received_at)).toBeGreaterThanOrEqual(before)
    expect(Date.parse(e.received_at)).toBeLessThanOrEqual(after)
    // Plain fields flatten as they are; a code is its string.
    for (const [key, spec] of Object.entries(connection.fields)) {
      if (spec.type === "number") expect(e[key], key).toBe(spec.max ?? 123)
      if (spec.type === "code") expect(e[key], key).toBe(spec.values?.at(-1) ?? "sample_code")
      if (spec.type === "histogram") {
        expect(e[key]).toEqual(HISTOGRAM.counts)
        expect(e[`${key}_count`]).toBe(10)
        expect(e[`${key}_max`]).toBe(45_000)
        expect([e[`${key}_p50`], e[`${key}_p95`], e[`${key}_p99`]]).toEqual([50, 45_000, 45_000])
      }
    }
    expect(Object.keys(e)).not.toContain("fields")
  })

  it("never writes a catalog field over a key the exporter owns", () => {
    for (const c of catalogs) {
      const compiled = CATALOGS.get(c.kind)!
      const parsed = parseBatch(batch([record(c)]), { records: 100 })
      const event = flattenRecord({ API_VERSION: "9", ENVIRONMENT: "x" }, parsed.client, parsed.records[0]!, { receivedAt: "2026-12-04T10:00:00.000Z", colo: "AMS", audience: null, userId: null, signedIn: false })
      expect(event).toMatchObject({ source: "client", kind: c.kind, colo: "AMS", environment: "x", api_version: "9" })
      for (const key of compiled.fields.keys()) expect(key in event || `field_${key}` in event, `${c.kind}.${key}`).toBe(true)
      for (const key of compiled.fields.keys()) if (RESERVED_KEYS.has(key)) expect(event, `${c.kind}.${key}`).toHaveProperty(`field_${key}`)
    }
    // app_exit.source (sentinel or metrickit) keeps its value beside the exporter's own source.
    const parsed = parseBatch(batch([record(appExit)]), { records: 100 })
    const event = flattenRecord({ API_VERSION: "9", ENVIRONMENT: "x" }, parsed.client, parsed.records[0]!, { receivedAt: "2026-12-04T10:00:00.000Z", colo: null, audience: null, userId: null, signedIn: false })
    expect(event).toMatchObject({ source: "client", field_source: appExit.fields.source!.values!.at(-1) })
  })

  it("reads percentiles the way the phone's LogHistogram does", () => {
    expect(histogramQuantile(new Array(15).fill(0), 0, 0.5)).toBeNull()
    const counts = new Array(15).fill(0)
    counts[2] = 3 // three values in the (2, 5] bucket
    expect(histogramQuantile(counts, 4.5, 0.5)).toBe(5)
    counts[14] = 1
    expect(histogramQuantile(counts, 77_000, 0.99)).toBe(77_000)
    expect(histogramQuantile(counts, 77_000, 0.5)).toBe(5)
  })

  it("leaves percentiles out of an empty histogram", async () => {
    const calls = fakeAxiom()
    const empty = { histogram: { version: 1, counts: new Array(15).fill(0), max: 0 } }
    await post(anon([record(connection, { fields: { ttu_ms: empty } })]))
    const e = calls[0]!.events[0]!
    expect(e).toMatchObject({ ttu_ms_count: 0, ttu_ms_max: 0 })
    expect(e).not.toHaveProperty("ttu_ms_p50")
  })

  it("still answers 202 when Axiom fails, and logs nothing but the status", async () => {
    const log = vi.spyOn(console, "log").mockImplementation(() => {})
    fakeAxiom(() => new Response("denied: token test-axiom-token", { status: 401 }))
    const r = await post(anon([record(launchCatalog)]))
    expect(r).toMatchObject({ status: 202, json: { accepted: 1, rejected: [] } })
    vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("network down test-axiom-token"))
    expect((await post(anon([record(launchCatalog)]))).status).toBe(202)
    const lines = log.mock.calls.map((c) => String(c[0]))
    expect(lines.some((l) => l.includes("telemetry export failed"))).toBe(true)
    expect(lines.join("\n")).not.toContain("test-axiom-token")
  })

  it("does not retry a failed export", async () => {
    const calls = fakeAxiom(() => new Response("", { status: 503 }))
    vi.spyOn(console, "log").mockImplementation(() => {})
    await post(anon([record(launchCatalog)]))
    expect(calls).toHaveLength(1)
  })

  it("validates and answers 202 with export_disabled when no token is set", async () => {
    const calls = fakeAxiom()
    const r = await post(anon([record(launchCatalog), record(launchCatalog, { kind: "nope" })]), { env: { AXIOM_TOKEN: undefined } })
    expect(r).toMatchObject({ status: 202, json: { accepted: 1, note: "export_disabled" } })
    expect(r.json.rejected).toHaveLength(1)
    expect(calls).toHaveLength(0)
  })
})

// MARK: Kill switch and health

describe("the remote kill switch", () => {
  it("advertises telemetry-v1 and the switch in /v1/health", async () => {
    const r = await call("GET", "/v1/health", undefined)
    expect(r.json.capabilities).toContain("telemetry-v1")
    expect(r.json.telemetry).toEqual({ enabled: true, sample_every: 1 })
  })

  it("reads the switch from vars", () => {
    expect(telemetrySwitch({})).toEqual({ enabled: true, sample_every: 1 })
    expect(telemetrySwitch({ TELEMETRY_ENABLED: "false", TELEMETRY_SAMPLE_EVERY: "10" })).toEqual({ enabled: false, sample_every: 10 })
    expect(telemetrySwitch({ TELEMETRY_ENABLED: " OFF " }).enabled).toBe(false)
    expect(telemetrySwitch({ TELEMETRY_ENABLED: "true", TELEMETRY_SAMPLE_EVERY: "0" }).sample_every).toBe(1)
    expect(telemetrySwitch({ TELEMETRY_SAMPLE_EVERY: "abc" }).sample_every).toBe(1)
  })

  it("drops every batch while it is off, and health says so", async () => {
    const calls = fakeAxiom()
    const off = { TELEMETRY_ENABLED: "false", TELEMETRY_SAMPLE_EVERY: "5" }
    expect(await post(batch([record(launchCatalog)]), { env: off })).toMatchObject({ status: 202, json: { accepted: 0, rejected: [], note: "telemetry_disabled" } })
    expect(calls).toHaveLength(0)
    const health = await handler.fetch(new Request("https://api.test/v1/health"), { ...testEnv, ...off } as Env, { waitUntil() {}, passThroughOnException() {} } as unknown as ExecutionContext)
    expect(((await health.json()) as any).telemetry).toEqual({ enabled: false, sample_every: 5 })
  })
})

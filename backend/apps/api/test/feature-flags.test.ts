import { env } from "cloudflare:workers"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { importJWK, SignJWT, type JWK } from "jose"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import worker from "../src/index.ts"
import { userIdFor } from "../src/domains/user.ts"
import { MemoryFeatureFlagsStore, setFeatureFlagsStoreForTest } from "../src/feature-flags/store.ts"

const ADMIN = "flags-admin-test-token-0123456789"
const runEnv = (extra: Record<string, string> = {}) =>
  ({ ...env, FEATURE_FLAGS_ADMIN_TOKEN: ADMIN, ...extra }) as any

const signStackToken = async (sub: string) => {
  const e = env as unknown as { STACK_PROJECT_ID: string; STACK_TEST_PRIVATE_JWK: string }
  return new SignJWT({ email: `${sub}@example.com`, email_verified: true })
    .setProtectedHeader({ alg: "ES256", kid: "stack-test" })
    .setIssuer(`https://api.stack-auth.com/api/v1/projects/${e.STACK_PROJECT_ID}`)
    .setAudience(e.STACK_PROJECT_ID)
    .setSubject(sub)
    .setIssuedAt()
    .setExpirationTime("10m")
    .sign(await importJWK(JSON.parse(e.STACK_TEST_PRIVATE_JWK) as JWK, "ES256"))
}

const call = async (
  method: string,
  path: string,
  opts: { body?: unknown; auth?: string; headers?: Record<string, string>; e?: unknown } = {}
) => {
  const ctx = createExecutionContext()
  const headers: Record<string, string> = {
    ...(opts.auth ? { authorization: `Bearer ${opts.auth}` } : {}),
    ...(opts.body !== undefined ? { "content-type": "application/json" } : {}),
    ...opts.headers
  }
  const req = new Request(`https://api.test${path}`, {
    method,
    headers,
    ...(opts.body !== undefined ? { body: typeof opts.body === "string" ? opts.body : JSON.stringify(opts.body) } : {})
  })
  const res = await worker.fetch!(req as any, (opts.e ?? runEnv()) as any, ctx)
  const text = await res.text()
  await waitOnExecutionContext(ctx)
  return { status: res.status, text, headers: res.headers, json: () => JSON.parse(text) }
}

beforeEach(() => {
  setFeatureFlagsStoreForTest(new MemoryFeatureFlagsStore())
})

afterEach(() => {
  setFeatureFlagsStoreForTest(null)
  vi.restoreAllMocks()
})

describe("cmux-next feature flags", () => {
  it("refuses admin routes without valid FEATURE_FLAGS_ADMIN_TOKEN", async () => {
    expect((await call("GET", "/internal/v1/flags")).status).toBe(401)
    expect((await call("GET", "/internal/v1/flags", { auth: "wrong-token-value-12345" })).status).toBe(401)
    expect((await call("POST", "/internal/v1/flags", { body: {}, auth: ADMIN, e: runEnv({ FEATURE_FLAGS_ADMIN_TOKEN: "" }) })).status).toBe(401)
  })

  it("enforces positive kebab-case flag names, owner, reviewBy, and reason", async () => {
    const badNeg = await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "disable-pricing-release", kind: "boolean", description: "bad", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create" }
    })
    expect(badNeg.status).toBe(400)

    const badSuffix = await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-pricing-wall", kind: "boolean", description: "bad", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create" }
    })
    expect(badSuffix.status).toBe(400)

    const ok = await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: {
        key: "onboarding-pricing-wall-release",
        kind: "boolean",
        description: "Shows the Pricing Wall after Make cmux yours",
        owner: "lawrencecchen",
        reviewBy: "2027-03-07",
        tags: ["onboarding", "pricing"],
        defaultValue: false,
        reason: "initial onboarding pricing wall flag"
      }
    })
    expect(ok.status).toBe(201)
    expect(ok.json().flag.key).toBe("onboarding-pricing-wall-release")
  })

  it("evaluates flags with deterministic rollouts, ETag 304, overrides, rules, segments, prerequisites, and schedules", async () => {
    // Create prerequisite + onboarding flags
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-pricing-wall-release", kind: "boolean", description: "Pricing wall", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create pricing wall" }
    })
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-mobile-qr-release", kind: "boolean", description: "iOS QR screen", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create mobile qr" }
    })
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-cloud-release", kind: "boolean", description: "Onboarding cloud", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create cloud" }
    })

    // Default starts at 0% rollout -> explicit false
    const initial = await call("POST", "/v1/flags/evaluate", { body: { installId: "inst_1", channel: "nightly", platform: "macos", appVersion: "0.95.0" } })
    expect(initial.status).toBe(200)
    expect(initial.json().featureFlags).toEqual({
      "onboarding-cloud-release": false,
      "onboarding-mobile-qr-release": false,
      "onboarding-pricing-wall-release": false
    })

    // GET supports strong ETag and 304 Not Modified
    const getFirst = await call("GET", "/v1/flags/evaluate?installId=inst_1&channel=nightly")
    expect(getFirst.status).toBe(200)
    const etag = getFirst.headers.get("etag")!
    expect(etag).toMatch(/^"[A-Za-z0-9_-]{43}"$/)
    const getAgain = await call("GET", "/v1/flags/evaluate?installId=inst_1&channel=nightly", { headers: { "if-none-match": etag } })
    expect(getAgain.status).toBe(304)

    // Segment + semver rule on mobile QR
    const seg = await call("PUT", "/internal/v1/flags/segments/nightly-macos", {
      auth: ADMIN,
      body: {
        description: "macOS nightly builds >= 0.90.0",
        rules: {
          groups: [[
            { attr: "platform", op: "eq", value: "macos" },
            { attr: "channel", op: "eq", value: "nightly" },
            { attr: "app_version", op: "semver_gte", value: "0.90.0" }
          ]]
        }
      }
    })
    expect(seg.status).toBe(200)

    const cfgRes = await call("PUT", "/internal/v1/flags/onboarding-mobile-qr-release/config/development", {
      auth: ADMIN,
      body: {
        enabled: true,
        offValue: false,
        bucketingUnit: "install_id",
        rules: [
          {
            id: "nightly-rule",
            clauses: [{ attr: "", op: "in_segment", value: "nightly-macos" }],
            serve: { value: true, payload: { testflightUrl: "https://testflight.apple.com/join/example" } }
          }
        ],
        fallthrough: { rollout: { percentage: 0, onValue: true, offValue: false } },
        prerequisites: [],
        schedule: null,
        reason: "enable mobile QR for nightly macOS >= 0.90.0"
      }
    })
    expect(cfgRes.status).toBe(200)
    expect(cfgRes.json().config.revision).toBe(2)

    const matched = await call("POST", "/v1/flags/evaluate", {
      body: { installId: "inst_1", channel: "nightly", platform: "macos", appVersion: "0.95.0" }
    })
    expect(matched.json().flags["onboarding-mobile-qr-release"]).toMatchObject({
      value: true,
      reason: "rule_match",
      ruleId: "nightly-rule",
      payload: { testflightUrl: "https://testflight.apple.com/join/example" }
    })
    const olderVersion = await call("POST", "/v1/flags/evaluate", {
      body: { installId: "inst_1", channel: "nightly", platform: "macos", appVersion: "0.89.9" }
    })
    expect(olderVersion.json().flags["onboarding-mobile-qr-release"].value).toBe(false)

    // Subject override wins for a specific install even on stable
    const ov = await call("PUT", "/internal/v1/flags/onboarding-pricing-wall-release/overrides/development", {
      auth: ADMIN,
      body: { subjectType: "install", subjectId: "inst_dogfood", value: true, reason: "dogfood pricing wall" }
    })
    expect(ov.status).toBe(200)
    const dogfood = await call("POST", "/v1/flags/evaluate", { body: { installId: "inst_dogfood", channel: "stable" } })
    expect(dogfood.json().flags["onboarding-pricing-wall-release"]).toMatchObject({ value: true, reason: "override" })

    // Unauthenticated callers cannot spoof user overrides
    await call("PUT", "/internal/v1/flags/onboarding-cloud-release/overrides/development", {
      auth: ADMIN,
      body: { subjectType: "user", subjectId: "user_secret", value: true, reason: "VIP user" }
    })
    const spoofAttempt = await call("POST", "/v1/flags/evaluate", {
      body: { installId: "inst_anon", userId: "user_secret" }
    })
    expect(spoofAttempt.json().flags["onboarding-cloud-release"].value).toBe(false)

    // Rollout + history + rollback + promote
    const rollout = await call("POST", "/internal/v1/flags/onboarding-pricing-wall-release/rollout/development", {
      auth: ADMIN,
      body: { percentage: 100, reason: "ship pricing wall to 100% in dev" }
    })
    expect(rollout.status).toBe(200)
    expect(rollout.json().config.revision).toBe(2)

    const rolled = await call("POST", "/v1/flags/evaluate", { body: { installId: "inst_random" } })
    expect(rolled.json().flags["onboarding-pricing-wall-release"].value).toBe(true)

    const promoted = await call("POST", "/internal/v1/flags/promote", {
      auth: ADMIN,
      body: { key: "onboarding-pricing-wall-release", fromEnv: "development", toEnv: "staging", reason: "promote to staging" }
    })
    expect(promoted.status).toBe(200)

    const simStaging = await call("POST", "/internal/v1/flags/simulate", {
      auth: ADMIN,
      body: { env: "staging", context: { installId: "inst_random" }, keys: ["onboarding-pricing-wall-release"] }
    })
    expect(simStaging.json().flags["onboarding-pricing-wall-release"].value).toBe(true)

    const rb = await call("POST", "/internal/v1/flags/onboarding-pricing-wall-release/rollback/development", {
      auth: ADMIN,
      body: { revision: 1, reason: "rollback to 0%" }
    })
    expect(rb.status).toBe(200)
    expect(rb.json().config.revision).toBe(3)
    const afterRb = await call("POST", "/v1/flags/evaluate", { body: { installId: "inst_random" } })
    expect(afterRb.json().flags["onboarding-pricing-wall-release"].value).toBe(false)

    const hist = await call("GET", "/internal/v1/flags/onboarding-pricing-wall-release/history/development", { auth: ADMIN })
    expect(hist.json().revisions.map((r: any) => r.revision)).toEqual([3, 2, 1])

    // Reject ReDoS regex patterns and handle unsafe prototype keys safely
    const redos = await call("PUT", "/internal/v1/flags/onboarding-pricing-wall-release/config/development", {
      auth: ADMIN,
      body: {
        enabled: true, offValue: false, bucketingUnit: "install_id",
        rules: [{ id: "bad", clauses: [{ attr: "channel", op: "regex", value: "(a+)+" }], serve: { value: true } }],
        fallthrough: { value: false }, prerequisites: [], schedule: null, reason: "test redos"
      }
    })
    expect(redos.status).toBe(400)

    const protoEval = await call("POST", "/v1/flags/evaluate", {
      body: { installId: "inst_1", keys: ["toString", "constructor", "__proto__", "onboarding-pricing-wall-release"] }
    })
    expect(protoEval.status).toBe(200)
    expect(Object.keys(protoEval.json().flags)).toEqual(["toString", "onboarding-pricing-wall-release"])
    expect(protoEval.json().flags.toString.reason).toBe("not_found")
  })

  it("supports progressive ramp schedules and prerequisites in simulate", async () => {
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-cloud-release", kind: "boolean", description: "Cloud onboarding", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create" }
    })
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-pricing-wall-release", kind: "boolean", description: "Pricing wall", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create" }
    })
    await call("PUT", "/internal/v1/flags/onboarding-cloud-release/config/development", {
      auth: ADMIN,
      body: {
        enabled: true,
        offValue: false,
        bucketingUnit: "install_id",
        rules: [],
        fallthrough: { rollout: { percentage: 0, onValue: true, offValue: false } },
        prerequisites: [],
        schedule: {
          startsAt: "2026-12-10T00:00:00Z",
          ramp: [
            { at: "2026-12-10T00:00:00Z", percentage: 0 },
            { at: "2026-12-12T00:00:00Z", percentage: 100 }
          ]
        },
        reason: "schedule ramp"
      }
    })
    await call("PUT", "/internal/v1/flags/onboarding-pricing-wall-release/config/development", {
      auth: ADMIN,
      body: {
        enabled: true,
        offValue: false,
        bucketingUnit: "install_id",
        rules: [],
        fallthrough: { value: true },
        prerequisites: [{ flagKey: "onboarding-cloud-release", equals: true }],
        schedule: null,
        reason: "require cloud flag"
      }
    })

    const beforeStart = await call("POST", "/internal/v1/flags/simulate", {
      auth: ADMIN,
      body: { env: "development", now: "2026-12-09T00:00:00Z", context: { installId: "inst_1" } }
    })
    expect(beforeStart.json().flags["onboarding-cloud-release"]).toMatchObject({ value: false, reason: "schedule_inactive" })
    expect(beforeStart.json().flags["onboarding-pricing-wall-release"]).toMatchObject({ value: false, reason: "prerequisite_failed" })

    const afterRamp = await call("POST", "/internal/v1/flags/simulate", {
      auth: ADMIN,
      body: { env: "development", now: "2026-12-13T00:00:00Z", context: { installId: "inst_1" } }
    })
    expect(afterRamp.json().flags["onboarding-cloud-release"]).toMatchObject({ value: true, reason: "fallthrough" })
    expect(afterRamp.json().flags["onboarding-pricing-wall-release"]).toMatchObject({ value: true, reason: "fallthrough" })
  })

  it("forwards lazy client exposures to PostHog batch API with $feature_flag_called and $feature/<key>", async () => {
    let posted: any = null
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      posted = { url: String(input), body: JSON.parse(String(init?.body ?? "{}")) }
      return new Response(JSON.stringify({ status: 1 }), { status: 200 })
    })
    const res = await call("POST", "/v1/flags/exposures", {
      e: runEnv({ POSTHOG_HOST: "https://posthog.test", POSTHOG_PROJECT_KEY: "phc_test_key" }),
      body: {
        distinctId: "inst_42",
        installId: "inst_42",
        channel: "nightly",
        platform: "macos",
        appVersion: "0.95.0",
        exposures: [
          { key: "onboarding-pricing-wall-release", value: true, revision: 2, reason: "rule_match" }
        ]
      }
    })
    expect(res.status).toBe(202)
    expect(res.json()).toEqual({ accepted: 1 })
    expect(posted.url).toBe("https://posthog.test/batch/")
    expect(posted.body.api_key).toBe("phc_test_key")
    expect(posted.body.batch[0]).toMatchObject({
      event: "$feature_flag_called",
      distinct_id: "inst_42",
      properties: {
        $feature_flag: "onboarding-pricing-wall-release",
        $feature_flag_response: true,
        "$feature/onboarding-pricing-wall-release": true,
        $feature_flag_version: 2,
        $feature_flag_reason: "rule_match",
        $geoip_disable: true,
        authenticated: false,
        product: "cmux-next"
      }
    })
  })

  it("correlates exposures and closed-schema product events with verified user_id, Sentry crash_install_id, commit, and Axiom logs", async () => {
    const logs: Array<Record<string, unknown>> = []
    vi.spyOn(console, "log").mockImplementation((msg: unknown) => {
      if (typeof msg === "string" && msg.startsWith("{")) {
        try {
          logs.push(JSON.parse(msg) as Record<string, unknown>)
        } catch {
          // ignore non-json
        }
      }
    })
    const warns: Array<Record<string, unknown>> = []
    vi.spyOn(console, "warn").mockImplementation((msg: unknown) => {
      if (typeof msg === "string" && msg.startsWith("{")) {
        try {
          warns.push(JSON.parse(msg) as Record<string, unknown>)
        } catch {
          // ignore
        }
      }
    })

    // 1. Admin rollout emits Axiom audit log
    await call("POST", "/internal/v1/flags", {
      auth: ADMIN,
      body: { key: "onboarding-pricing-wall-release", kind: "boolean", description: "Pricing wall", owner: "lawrencecchen", reviewBy: "2027-03-07", defaultValue: false, reason: "create flag" }
    })
    await call("POST", "/internal/v1/flags/onboarding-pricing-wall-release/rollout/development", {
      auth: ADMIN,
      body: { enabled: true, percentage: 100, reason: "turn on for correlation test" }
    })
    expect(logs.some((l) => l.msg === "feature_flags.admin.mutation" && l.op === "rollout" && l.flag_key === "onboarding-pricing-wall-release" && l.rollout_pct === 100)).toBe(true)

    // 2. Authenticated evaluate logs active_flags, crash_install_id, commit
    const e = env as unknown as { STACK_PROJECT_ID: string }
    const expectedUserId = userIdFor(e.STACK_PROJECT_ID, "user_corr_1")
    const bearer = await signStackToken("user_corr_1")
    const evalRes = await call("POST", "/v1/flags/evaluate", {
      auth: bearer,
      body: {
        installId: "inst_corr_1",
        crashInstallId: "11111111-2222-3333-4444-555555555555",
        commit: "abcdef0123456789deadbeef",
        channel: "nightly",
        platform: "macos",
        appVersion: "2.0.0"
      }
    })
    expect(evalRes.status).toBe(200)
    expect(logs.some((l) =>
      l.msg === "feature_flags.evaluate" &&
      l.crash_install_id === "11111111-2222-3333-4444-555555555555" &&
      l.commit === "abcdef012345" &&
      l.authenticated === true &&
      Array.isArray(l.active_flags) &&
      (l.active_flags as Array<string>).includes("onboarding-pricing-wall-release")
    )).toBe(true)

    // 3. Authenticated /v1/flags/events emits $identify + event with verified user_id, $feature/*, $active_feature_flags, and strips unknown props
    const postedBatches: Array<any> = []
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      postedBatches.push({ url: String(input), body: JSON.parse(String(init?.body ?? "{}")) })
      return new Response(JSON.stringify({ status: 1 }), { status: 200 })
    })

    const badEvent = await call("POST", "/v1/flags/events", {
      body: { distinctId: "inst_corr_1", events: [{ event: "arbitrary_pii_event", properties: {} }] }
    })
    expect(badEvent.status).toBe(400)

    const badExposure = await call("POST", "/v1/flags/exposures", {
      body: { distinctId: "inst_corr_1", exposures: [{ key: "onboarding-pricing-wall-release", value: { pii: "secret" } }] }
    })
    expect(badExposure.status).toBe(400)

    // Unauthenticated callers cannot spoof a victim's `user_*` distinct_id in PostHog
    const spoofRes = await call("POST", "/v1/flags/events", {
      e: runEnv({ POSTHOG_HOST: "https://posthog.test", POSTHOG_PROJECT_KEY: "phc_test_key" }),
      body: { distinctId: expectedUserId, events: [{ event: "onboarding_started", properties: { stage: "splash" } }] }
    })
    expect(spoofRes.status).toBe(202)
    expect(postedBatches[0].body.batch[0].distinct_id).toBe(`anon_${expectedUserId}`)
    postedBatches.length = 0

    const evRes = await call("POST", "/v1/flags/events", {
      auth: bearer,
      e: runEnv({ POSTHOG_HOST: "https://posthog.test", POSTHOG_PROJECT_KEY: "phc_test_key" }),
      body: {
        distinctId: "inst_corr_1",
        installId: "inst_corr_1",
        crashInstallId: "11111111-2222-3333-4444-555555555555",
        commit: "abcdef0123456789",
        channel: "nightly",
        platform: "macos",
        appVersion: "2.0.0",
        flags: {
          "onboarding-pricing-wall-release": true,
          "onboarding-mobile-qr-release": false
        },
        events: [
          {
            event: "onboarding_cta_clicked",
            properties: {
              stage: "pricing_wall",
              action: "open_billing",
              plan: "pro",
              active_stage_count: 8,
              secret_user_text: "must-be-stripped"
            }
          }
        ]
      }
    })
    expect(evRes.status).toBe(202)
    expect(evRes.json()).toEqual({ accepted: 1 })
    expect(postedBatches).toHaveLength(1)
    expect(postedBatches[0].body.batch).toHaveLength(2)
    expect(postedBatches[0].body.batch[0]).toMatchObject({
      event: "$identify",
      distinct_id: expectedUserId,
      properties: {
        $anon_distinct_id: "inst_corr_1",
        $geoip_disable: true
      }
    })
    expect(postedBatches[0].body.batch[1]).toMatchObject({
      event: "onboarding_cta_clicked",
      distinct_id: expectedUserId,
      properties: {
        user_id: expectedUserId,
        authenticated: true,
        install_id: "inst_corr_1",
        crash_install_id: "11111111-2222-3333-4444-555555555555",
        commit: "abcdef012345",
        "$feature/onboarding-pricing-wall-release": true,
        "$feature/onboarding-mobile-qr-release": false,
        $active_feature_flags: ["onboarding-pricing-wall-release"],
        stage: "pricing_wall",
        action: "open_billing",
        plan: "pro",
        active_stage_count: 8,
        $geoip_disable: true
      }
    })
    expect(postedBatches[0].body.batch[1].properties.secret_user_text).toBeUndefined()
    expect(logs.some((l) => l.msg === "feature_flags.event" && l.crash_install_id === "11111111-2222-3333-4444-555555555555")).toBe(true)

    // 4. PostHog non-2xx emits warning log for Axiom alerting
    vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(new Response("upstream error", { status: 502 }))
    const failRes = await call("POST", "/v1/flags/events", {
      e: runEnv({ POSTHOG_HOST: "https://posthog.test", POSTHOG_PROJECT_KEY: "phc_test_key" }),
      body: {
        distinctId: "inst_corr_1",
        events: [{ event: "onboarding_started", properties: { stage: "splash" } }]
      }
    })
    expect(failRes.status).toBe(202)
    expect(warns.some((w) => w.msg === "feature_flags.posthog.forward_failed" && w.kind === "events" && w.status === 502)).toBe(true)
  })
})

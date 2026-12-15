import { env, exports } from "cloudflare:workers"
import { createLocalJWKSet, decodeJwt, errors as joseErrors, exportJWK, generateKeyPair, importJWK, SignJWT, type JWK } from "jose"
import { describe, expect, it, vi } from "vitest"
import { CI_SESSION_PATH, GITHUB_ACTIONS_ISSUER, handleCiSession, matchCiSessionToken, parseCiSessionTrust } from "../src/ci-session.ts"
import type { Env } from "../src/env.ts"
import type { StackServer } from "../src/stack-server.ts"
// @ts-expect-error a Vite raw import (the test runner bundles it; the Worker build never sees it)
import wranglerText from "../wrangler.jsonc?raw"

/**
 * ci-session.ts (hq#7076): a GitHub Actions job signs in as one test account by its OIDC token. Only a token
 * GitHub signed whose audience, repository, ref, workflow_ref and job_workflow_ref all equal a row's gets a
 * session, for that row's one Stack user, ending within the row's ttl.
 */

const worker = (exports as unknown as { default: Fetcher }).default
const testEnv = env as unknown as Env & { GITHUB_ACTIONS_TEST_PRIVATE_JWK: string }

const WORKFLOW = "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/main"
const ROW = {
  id: "ci-cloud-journey-prod",
  audience: "https://cloud-api.cmux.dev",
  repository: "manaflow-ai/cmux",
  repositoryId: "1144115288",
  ref: "refs/heads/main",
  workflowRef: WORKFLOW,
  events: ["schedule", "workflow_dispatch"],
  subject: "repo:manaflow-ai/cmux:ref:refs/heads/main",
  stackUser: "stack-user-journey",
  ttlSeconds: 2400
}
const CLAIMS = {
  repository: "manaflow-ai/cmux",
  repository_id: "1144115288",
  ref: "refs/heads/main",
  workflow_ref: WORKFLOW,
  job_workflow_ref: WORKFLOW,
  event_name: "schedule",
  run_id: "123",
  sub: "repo:manaflow-ai/cmux:ref:refs/heads/main"
}

const github = await generateKeyPair("RS256", { extractable: true })
const getKey = createLocalJWKSet({ keys: [{ ...(await exportJWK(github.publicKey)), kid: "gh1", alg: "RS256" }] })

const token = (claims: Record<string, unknown> = {}, opts: { iss?: string; aud?: string; key?: CryptoKey; iat?: number; exp?: number } = {}) =>
  new SignJWT({ jti: crypto.randomUUID(), ...CLAIMS, ...claims })
    .setProtectedHeader({ alg: "RS256", kid: "gh1" })
    .setIssuer(opts.iss ?? GITHUB_ACTIONS_ISSUER)
    .setAudience(opts.aud ?? ROW.audience)
    .setIssuedAt(opts.iat ?? Math.floor(Date.now() / 1000))
    .setExpirationTime(opts.exp ?? (opts.iat ?? Math.floor(Date.now() / 1000)) + 300)
    .sign(opts.key ?? github.privateKey)

const fakeJwt = (exp: number) => ["e30", Buffer.from(JSON.stringify({ exp })).toString("base64url"), "sig"].join(".")

const fakeStack = () => {
  const createSession = vi.fn(async (_user: string, _ms: number | undefined) => ({ access_token: fakeJwt(Math.floor(Date.now() / 1000) + 600), refresh_token: "refresh-never-returned" }))
  return { stack: { createSession } as unknown as StackServer, createSession }
}

const memoryClaims = () => {
  const seen = new Set<string>()
  return async (jti: string) => (seen.has(jti) ? false : (seen.add(jti), true))
}

const call = (bearer: string | undefined, trust: unknown = [ROW], stack = fakeStack().stack) =>
  handleCiSession(
    new Request(`https://cloud-api.cmux.dev${CI_SESSION_PATH}`, { method: "POST", headers: bearer ? { authorization: `Bearer ${bearer}` } : {} }),
    { ...testEnv, CI_SESSION_TRUST: JSON.stringify(trust) } as Env,
    { getKey, stack, claimOnce: memoryClaims() }
  )

describe("CI_SESSION_TRUST rows", () => {
  it("parses a row and refuses one that is loose, long-lived or inconsistent", () => {
    expect(parseCiSessionTrust(JSON.stringify([ROW])).rows).toHaveLength(1)
    expect(parseCiSessionTrust(undefined)).toEqual({ ok: true, rows: [] })
    for (const bad of [
      { ...ROW, ttlSeconds: 86_400 },
      { ...ROW, ttlSeconds: 0 },
      { ...ROW, ref: "refs/heads/*" },
      { ...ROW, workflowRef: "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml" },
      // The workflow file must be in the row's repository and run from the row's ref.
      { ...ROW, workflowRef: "someone/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/main" },
      { ...ROW, workflowRef: "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/feat-cmux-next" },
      { ...ROW, audience: "http://cloud-api.cmux.dev" },
      { ...ROW, id: "cloud-journey" },
      { ...ROW, stackUser: "" },
      { ...ROW, extra: true },
      { ...ROW, repositoryId: undefined },
      { ...ROW, subject: undefined },
      { ...ROW, subject: "repo:someone/cmux:ref:refs/heads/main" },
      { ...ROW, events: [] },
      { ...ROW, events: ["pull_request_target"] },
      { ...ROW, events: ["schedule", "pull_request"] },
      { ...ROW, refreshable: "true" },
      { ...ROW, refreshable: 1 }
    ]) {
      expect(parseCiSessionTrust(JSON.stringify([bad])).ok, JSON.stringify(bad)).toBe(false)
    }
    expect(parseCiSessionTrust(JSON.stringify([ROW, ROW])).ok).toBe(false)
    expect(parseCiSessionTrust("{").ok).toBe(false)
  })
})

describe("CI_SESSION_TRUST workflows lists", () => {
  const { workflowRef: _one, ...LIST } = ROW
  it("takes one row for several files of its repository at its ref, and refuses a mixed, empty or path-like list", () => {
    expect(parseCiSessionTrust(JSON.stringify([{ ...LIST, workflows: ["a.yml", "b.yaml"] }])).ok).toBe(true)
    for (const bad of [
      { ...ROW, workflows: ["a.yml"] },
      LIST,
      { ...LIST, workflows: [] },
      { ...LIST, workflows: ["a.yml", "a.yml"] },
      { ...LIST, workflows: ["../x.yml"] },
      { ...LIST, workflows: ["other/repo/.github/workflows/a.yml@refs/heads/main"] },
      { ...LIST, workflows: ["a.txt"] }
    ]) expect(parseCiSessionTrust(JSON.stringify([bad])).ok, JSON.stringify(bad)).toBe(false)
  })

  it("matches a listed file's own job only", async () => {
    const rows = parseCiSessionTrust(JSON.stringify([{ ...LIST, workflows: ["a.yml", "cloud-journey-prod.yml"] }])).rows
    expect(await matchCiSessionToken(await token(), rows, getKey)).toMatchObject({ ok: true, workflow: WORKFLOW })
    const a = "manaflow-ai/cmux/.github/workflows/a.yml@refs/heads/main"
    expect(await matchCiSessionToken(await token({ workflow_ref: a, job_workflow_ref: a }), rows, getKey)).toMatchObject({ ok: true, workflow: a })
    // A listed file calling another listed file's reusable job is not that file's own job.
    expect(await matchCiSessionToken(await token({ workflow_ref: a, job_workflow_ref: WORKFLOW }), rows, getKey)).toMatchObject({ ok: false })
    const other = "manaflow-ai/cmux/.github/workflows/b.yml@refs/heads/main"
    expect(await matchCiSessionToken(await token({ workflow_ref: other, job_workflow_ref: other }), rows, getKey)).toMatchObject({ ok: false })
  })
})

describe("matching a GitHub Actions token", () => {
  it("matches main's own cloud-journey-prod.yml run", async () => {
    const m = await matchCiSessionToken(await token(), [ROW], getKey)
    expect(m).toMatchObject({ ok: true, row: { id: ROW.id }, runId: "123" })
  })

  it("matches a token without job_workflow_ref (a job of the calling file itself)", async () => {
    expect(await matchCiSessionToken(await token({ job_workflow_ref: undefined }), [ROW], getKey)).toMatchObject({ ok: true })
  })

  it("refuses a token from another repository, ref or workflow", async () => {
    const other = "manaflow-ai/cmux/.github/workflows/other.yml@refs/heads/main"
    const branch = "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/feat-cmux-next"
    const fork = "someone/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/main"
    for (const claims of [
      { repository: "someone/cmux" },
      { repository_id: "1" },
      { repository: "someone/cmux", repository_id: "1", workflow_ref: fork, job_workflow_ref: fork },
      { ref: "refs/heads/feat-cmux-next" },
      { ref: "refs/heads/feat-cmux-next", workflow_ref: branch, job_workflow_ref: branch },
      { ref: "refs/pull/1/merge" },
      { workflow_ref: other, job_workflow_ref: other },
      // A job defined in another (reusable) workflow, called from the trusted file.
      { job_workflow_ref: "manaflow-ai/cmux/.github/workflows/reusable.yml@refs/heads/main" },
      { jti: undefined },
      // A pull_request_target run of the trusted file at main (it could run a fork's code), and other events.
      { event_name: "pull_request_target" },
      { event_name: "pull_request" },
      { event_name: "push" },
      { event_name: undefined },
      { repository_id: undefined },
      // Same repository, ref, workflow and event, but a different subject: a job run under an environment, or none.
      { sub: "repo:manaflow-ai/cmux:environment:cmux-next-cloud-journey" },
      { sub: "repo:manaflow-ai/cmux:ref:refs/heads/main:extra" },
      { sub: undefined }
    ]) {
      expect(await matchCiSessionToken(await token(claims), [ROW], getKey), JSON.stringify(claims)).toMatchObject({ ok: false })
    }
  })

  it("refuses a wrong audience, a foreign key, an old token and a non-GitHub issuer", async () => {
    expect(await matchCiSessionToken(await token({}, { aud: "https://vm.cmux.dev" }), [ROW], getKey)).toEqual({ ok: false, reason: "invalid" })
    // A list of audiences that includes the row's is still refused: GitHub mints one.
    const multi = await new SignJWT({ jti: crypto.randomUUID(), ...CLAIMS, aud: [ROW.audience, "https://other.example"] }).setProtectedHeader({ alg: "RS256", kid: "gh1" }).setIssuer(GITHUB_ACTIONS_ISSUER).setIssuedAt().setExpirationTime("5m").sign(github.privateKey)
    expect(await matchCiSessionToken(multi, [ROW], getKey)).toEqual({ ok: false, reason: "no-match" })
    const stranger = await generateKeyPair("RS256", { extractable: true })
    expect(await matchCiSessionToken(await token({}, { key: stranger.privateKey }), [ROW], getKey)).toEqual({ ok: false, reason: "invalid" })
    // Unexpired, but minted 20 minutes ago: past the 15-minute age cap.
    const now = Math.floor(Date.now() / 1000)
    expect(await matchCiSessionToken(await token({}, { iat: now - 20 * 60, exp: now + 300 }), [ROW], getKey)).toEqual({ ok: false, reason: "invalid" })
    expect(await matchCiSessionToken(await token({}, { iss: "https://example.com" }), [ROW], getKey)).toEqual({ ok: false, reason: "not-github" })
    expect(await matchCiSessionToken(await token(), [], getKey)).toEqual({ ok: false, reason: "no-trust" })
  })
})

describe(`POST ${CI_SESSION_PATH}`, () => {
  it("opens a session for the row's one user that ends within the run, and returns no refresh token", async () => {
    const { stack, createSession } = fakeStack()
    const r = await call(await token(), [ROW], stack)
    expect(r.status).toBe(200)
    const body = (await r.json()) as Record<string, string>
    expect(createSession).toHaveBeenCalledExactlyOnceWith(ROW.stackUser, ROW.ttlSeconds * 1000)
    expect(body.user).toBe(ROW.stackUser)
    expect(JSON.stringify(body)).not.toContain("refresh-never-returned")
    expect(decodeJwt(body.access_token!).exp).toBeGreaterThan(0)
    expect(Date.parse(body.session_expires_at!) - Date.now()).toBeLessThanOrEqual(ROW.ttlSeconds * 1000)
    expect(Date.parse(body.expires_at!)).toBeLessThanOrEqual(Date.parse(body.session_expires_at!))
  })

  it("returns the refresh token only for a refreshable row, with the same ttl", async () => {
    expect(parseCiSessionTrust(JSON.stringify([{ ...ROW, refreshable: true }])).ok).toBe(true)
    expect(parseCiSessionTrust(JSON.stringify([{ ...ROW, refreshable: false }])).ok).toBe(true)
    const { stack, createSession } = fakeStack()
    const r = await call(await token(), [{ ...ROW, refreshable: true }], stack)
    expect(r.status).toBe(200)
    const body = (await r.json()) as Record<string, string>
    expect(body.refresh_token).toBe("refresh-never-returned")
    expect(createSession).toHaveBeenCalledExactlyOnceWith(ROW.stackUser, ROW.ttlSeconds * 1000)
    const off = (await (await call(await token(), [{ ...ROW, refreshable: false }])).json()) as Record<string, string>
    expect(off.refresh_token).toBeUndefined()
  })

  it("never trusts a refreshable row in production, and never returns a refresh token there", async () => {
    const refreshable = JSON.stringify([{ ...ROW, refreshable: true }])
    expect(parseCiSessionTrust(refreshable, "production")).toEqual({ ok: false, rows: [] })
    expect(parseCiSessionTrust(JSON.stringify([ROW, { ...ROW, id: "ci-other", refreshable: true }]), "production").ok).toBe(false)
    expect(parseCiSessionTrust(refreshable, "staging").ok).toBe(true)
    expect(parseCiSessionTrust(JSON.stringify([{ ...ROW, refreshable: false }]), "production").ok).toBe(true)
    const { stack, createSession } = fakeStack()
    const refused = await handleCiSession(
      new Request(`https://cloud-api.cmux.dev${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${await token()}` } }),
      { ...testEnv, ENVIRONMENT: "production", CI_SESSION_TRUST: refreshable } as Env,
      { getKey, stack, claimOnce: memoryClaims() }
    )
    expect(refused.status).toBe(401)
    expect(JSON.stringify(await refused.json())).not.toContain("refresh-never-returned")
    expect(createSession).not.toHaveBeenCalled()
  })

  it("refuses every mismatch with the same 401 and opens no session", async () => {
    const { stack, createSession } = fakeStack()
    for (const claims of [{ ref: "refs/heads/feat-cmux-next" }, { repository: "someone/cmux" }, { job_workflow_ref: "manaflow-ai/cmux/.github/workflows/x.yml@refs/heads/main" }]) {
      const r = await call(await token(claims), [ROW], stack)
      expect(r.status).toBe(401)
      expect(await r.json()).toEqual({ error: "this token is not trusted to sign in" })
    }
    expect((await call(undefined, [ROW], stack)).status).toBe(401)
    expect((await call(await token(), [{ ...ROW, ttlSeconds: 86_400 }], stack)).status).toBe(401)
    expect(createSession).not.toHaveBeenCalled()
  })

  it("refuses a replayed token, also through the Durable Object store", async () => {
    const { stack, createSession } = fakeStack()
    const once = memoryClaims()
    const t = await token()
    const req = () => new Request(`https://cloud-api.cmux.dev${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${t}` } })
    const e = { ...testEnv, CI_SESSION_TRUST: JSON.stringify([ROW]) } as Env
    expect((await handleCiSession(req(), e, { getKey, stack, claimOnce: once })).status).toBe(200)
    expect((await handleCiSession(req(), e, { getKey, stack, claimOnce: once })).status).toBe(401)
    expect(createSession).toHaveBeenCalledTimes(1)
    // The real store: the first claim of an id wins, a second is refused until it expires.
    const t2 = await token()
    expect((await handleCiSession(new Request(`https://x${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${t2}` } }), e, { getKey, stack })).status).toBe(200)
    expect((await handleCiSession(new Request(`https://x${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${t2}` } }), e, { getKey, stack })).status).toBe(401)
  })

  it("answers 503, not a refusal, when GitHub's keys cannot be read", async () => {
    const { stack, createSession } = fakeStack()
    // A timeout, and jose's generic error for a JWKS HTTP 4xx/5xx answer.
    for (const failure of [new joseErrors.JWKSTimeout(), new joseErrors.JOSEError("Expected 200 OK from the JSON Web Key Set HTTP response"), new TypeError("fetch failed")]) {
      const down = async () => {
        throw failure
      }
      const r = await handleCiSession(new Request(`https://x${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${await token()}` } }), { ...testEnv, CI_SESSION_TRUST: JSON.stringify([ROW]) } as Env, { getKey: down, stack, claimOnce: memoryClaims() })
      expect(r.status, String(failure)).toBe(503)
    }
    expect(createSession).not.toHaveBeenCalled()
  })

  it("is routed by the Worker and trusts no job without CI_SESSION_TRUST", async () => {
    const key = await importJWK(JSON.parse(testEnv.GITHUB_ACTIONS_TEST_PRIVATE_JWK) as JWK, "RS256")
    const signed = await new SignJWT(CLAIMS).setProtectedHeader({ alg: "RS256", kid: "github-actions-test" }).setIssuer(GITHUB_ACTIONS_ISSUER).setAudience(ROW.audience).setIssuedAt().setExpirationTime("5m").sign(key)
    const r = await worker.fetch(`https://api.test${CI_SESSION_PATH}`, { method: "POST", headers: { authorization: `Bearer ${signed}` } })
    expect(r.status).toBe(401)
  })
})

/** JSONC to JSON: drops comments outside strings (wrangler.jsonc has no trailing commas). */
const stripComments = (text: string): string => {
  let out = ""
  for (let i = 0; i < text.length; i++) {
    const c = text[i]!
    if (c === '"') {
      let j = i + 1
      while (j < text.length && text[j] !== '"') j += text[j] === "\\" ? 2 : 1
      out += text.slice(i, j + 1)
      i = j
    } else if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++
      out += "\n"
    } else out += c
  }
  return out
}

// cmux#35703: the production journey's sign-in failed because production trusted no job. The production Worker's
// own CI_SESSION_TRUST must hold exactly main's cloud-journey-prod.yml row for the production test account.
describe("the production Worker's CI_SESSION_TRUST", () => {
  // main's cloud-journey-prod.yml job runs in this environment (its Claude login), so GitHub sets this sub.
  const ENV_SUB = "repo:manaflow-ai/cmux:environment:cmux-next-cloud-journey"
  const production = (JSON.parse(stripComments(wranglerText as string)) as { env: { production: { name: string; vars: Record<string, string> } } }).env.production
  const parsed = parseCiSessionTrust(production.vars.CI_SESSION_TRUST, production.vars.ENVIRONMENT)

  it("is valid and holds the one cloud-journey-prod row for cmux-cloud-capture-prod@manaflow.dev", () => {
    expect(production.name).toBe("cmux-api")
    expect(production.vars.ENVIRONMENT).toBe("production")
    expect(parsed.ok).toBe(true)
    expect(parsed.rows).toEqual([{ ...ROW, subject: ENV_SUB, stackUser: "3d89cfba-ac68-4e64-93aa-370a913a8b1c" }])
  })

  it("trusts main's scheduled and dispatched runs of the file, and refuses its other runs", async () => {
    expect(await matchCiSessionToken(await token({ sub: ENV_SUB }), parsed.rows, getKey)).toMatchObject({ ok: true, row: { id: "ci-cloud-journey-prod" } })
    expect(await matchCiSessionToken(await token({ sub: ENV_SUB, event_name: "workflow_dispatch" }), parsed.rows, getKey)).toMatchObject({ ok: true })
    for (const claims of [
      // The same file with no environment, or under another environment, is not the trusted job.
      {},
      { sub: "repo:manaflow-ai/cmux:environment:cmux-next-vm-image-dev" },
      { sub: ENV_SUB, event_name: "pull_request" },
      { sub: ENV_SUB, workflow_ref: "manaflow-ai/cmux/.github/workflows/other.yml@refs/heads/main" },
      { event_name: "pull_request" },
      { ref: "refs/heads/feat-cmux-next", sub: "repo:manaflow-ai/cmux:ref:refs/heads/feat-cmux-next" }
    ]) {
      expect(await matchCiSessionToken(await token(claims), parsed.rows, getKey), JSON.stringify(claims)).toMatchObject({ ok: false })
    }
    expect(await matchCiSessionToken(await token({ sub: ENV_SUB }, { aud: "https://cloud-api-staging.cmux.dev" }), parsed.rows, getKey)).toMatchObject({ ok: false })
  })
})

// cmuxterm-hq's cloud-chaos.yml carrier probe signed in with the staging capture password, which cmux run 46317135814
// rotated (EMAIL_PASSWORD_MISMATCH on every run). Staging's own CI_SESSION_TRUST lets exactly that job sign in by OIDC,
// and hq's synthetic-probes.yml (app-chat-staging, the same account and environment) with a refreshable session.
describe("the staging Worker's CI_SESSION_TRUST", () => {
  const HQ_WORKFLOW = "manaflow-ai/cmuxterm-hq/.github/workflows/cloud-chaos.yml@refs/heads/main"
  const PROBES_WORKFLOW = "manaflow-ai/cmuxterm-hq/.github/workflows/synthetic-probes.yml@refs/heads/main"
  const ENV_SUB = "repo:manaflow-ai/cmuxterm-hq:environment:cloud-capture"
  const AUD = "https://cloud-api-staging.cmux.dev"
  const HQ_CLAIMS = { repository: "manaflow-ai/cmuxterm-hq", repository_id: "1162953520", workflow_ref: HQ_WORKFLOW, job_workflow_ref: HQ_WORKFLOW, sub: ENV_SUB }
  const staging = (JSON.parse(stripComments(wranglerText as string)) as { env: { staging: { name: string; vars: Record<string, string> } } }).env.staging
  const parsed = parseCiSessionTrust(staging.vars.CI_SESSION_TRUST, staging.vars.ENVIRONMENT)

  const CHAOS_ROW = {
    id: "ci-cloud-chaos-carrier-staging",
    audience: AUD,
    repository: "manaflow-ai/cmuxterm-hq",
    repositoryId: "1162953520",
    ref: "refs/heads/main",
    workflowRef: HQ_WORKFLOW,
    events: ["schedule", "workflow_dispatch"],
    subject: ENV_SUB,
    stackUser: "6a6635a7-ef50-4d0c-b5af-d2292155264c",
    ttlSeconds: 3600
  }

  it("is valid and holds the cloud-chaos carrier and app-chat-staging rows for cmux-cloud-capture@manaflow.dev", () => {
    expect(staging.name).toBe("cmux-api-staging")
    expect(parsed.ok).toBe(true)
    expect(parsed.rows.slice(0, 2)).toEqual([CHAOS_ROW, { ...CHAOS_ROW, id: "ci-app-chat-staging", workflowRef: PROBES_WORKFLOW, refreshable: true }])
  })

  // Every other hq main workflow that signs in as the capture account has its own row, so no capture job reads the stored
  // password (a rotation broke them all on 11-29; Leo 2026-12-01: use the stub sign-in already designed).
  // Rows group files that share every other field (one row per events set), so the var stays under Cloudflare's
  // 5.1 kB text-binding cap; each file keeps its own events.
  const HQ_FILES: ReadonlyArray<[string, string, ReadonlyArray<string>]> = [
    ["ci-hq-capture-push", "apns-env-measure.yml", ["push", "workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-api-perf.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-scheduled", "cloud-capture-reaper.yml", ["schedule", "workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-create-latency.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-idle-wake-e2e.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-platform-probe.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-round-trip-e2e.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-team-invite-readback.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "cloud-workload-bench.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-scheduled", "fleet-reconciler-screen-share-stage-submit.yml", ["schedule", "workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "pairing-invite-e2e.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-dispatch", "pr-capture-cloud.yml", ["workflow_dispatch"]],
    ["ci-hq-capture-scheduled", "secrets-probes.yml", ["schedule", "workflow_dispatch"]]
  ]
  const hqRef = (file: string) => `manaflow-ai/cmuxterm-hq/.github/workflows/${file}@refs/heads/main`

  it("holds the other hq capture workflows in rows by events set, each file once", () => {
    const { workflowRef: _one, ...shared } = CHAOS_ROW
    const ids = [...new Set(HQ_FILES.map(([id]) => id))]
    expect(parsed.rows.slice(2)).toEqual(
      ids.map((id) => ({ ...shared, id, workflows: HQ_FILES.filter(([i]) => i === id).map(([, file]) => file), events: HQ_FILES.find(([i]) => i === id)![2] }))
    )
  })

  it("matches each hq capture workflow to its own row only, and refuses its pull_request or branch runs", async () => {
    for (const [id, file, events] of HQ_FILES) {
      const claims = { ...HQ_CLAIMS, workflow_ref: hqRef(file), job_workflow_ref: hqRef(file), event_name: events[0] }
      expect(await matchCiSessionToken(await token(claims, { aud: AUD }), parsed.rows, getKey), id).toMatchObject({ ok: true, row: { id } })
      for (const bad of [{ ...claims, event_name: "pull_request" }, { ...claims, ref: "refs/heads/lane/x" }, { ...claims, sub: "repo:manaflow-ai/cmuxterm-hq:ref:refs/heads/main" }]) {
        expect(await matchCiSessionToken(await token(bad, { aud: AUD }), parsed.rows, getKey), `${id} ${JSON.stringify(bad)}`).toMatchObject({ ok: false })
      }
    }
    // schedule only where the file has a schedule.
    const apns = { ...HQ_CLAIMS, workflow_ref: hqRef("apns-env-measure.yml"), job_workflow_ref: hqRef("apns-env-measure.yml"), event_name: "schedule" }
    expect(await matchCiSessionToken(await token(apns, { aud: AUD }), parsed.rows, getKey)).toMatchObject({ ok: false })
  })

  it("matches each workflow to its own row only", async () => {
    const probes = { ...HQ_CLAIMS, workflow_ref: PROBES_WORKFLOW, job_workflow_ref: PROBES_WORKFLOW }
    expect(await matchCiSessionToken(await token(probes, { aud: AUD }), parsed.rows, getKey)).toMatchObject({ ok: true, row: { id: "ci-app-chat-staging", refreshable: true } })
    expect(await matchCiSessionToken(await token(HQ_CLAIMS, { aud: AUD }), parsed.rows, getKey)).toMatchObject({ ok: true, row: { id: "ci-cloud-chaos-carrier-staging" } })
    const chaosOnly = parsed.rows.filter((r) => r.id === "ci-cloud-chaos-carrier-staging")
    const probesOnly = parsed.rows.filter((r) => r.id === "ci-app-chat-staging")
    expect(await matchCiSessionToken(await token(probes, { aud: AUD }), chaosOnly, getKey)).toMatchObject({ ok: false })
    expect(await matchCiSessionToken(await token(HQ_CLAIMS, { aud: AUD }), probesOnly, getKey)).toMatchObject({ ok: false })
    // The probes file's job_workflow_ref naming another file (a reusable workflow) is not the trusted job.
    expect(await matchCiSessionToken(await token({ ...probes, job_workflow_ref: HQ_WORKFLOW }, { aud: AUD }), probesOnly, getKey)).toMatchObject({ ok: false })
  })

  it("trusts hq main's scheduled and dispatched carrier runs, and refuses other runs", async () => {
    expect(await matchCiSessionToken(await token(HQ_CLAIMS, { aud: AUD }), parsed.rows, getKey)).toMatchObject({ ok: true, row: { id: "ci-cloud-chaos-carrier-staging" } })
    expect(await matchCiSessionToken(await token({ ...HQ_CLAIMS, event_name: "workflow_dispatch" }, { aud: AUD }), parsed.rows, getKey)).toMatchObject({ ok: true })
    for (const claims of [
      { ...HQ_CLAIMS, sub: "repo:manaflow-ai/cmuxterm-hq:ref:refs/heads/main" },
      { ...HQ_CLAIMS, event_name: "pull_request" },
      { ...HQ_CLAIMS, ref: "refs/heads/lane/x" },
      { ...HQ_CLAIMS, workflow_ref: "manaflow-ai/cmuxterm-hq/.github/workflows/other.yml@refs/heads/main" },
      { ...HQ_CLAIMS, repository_id: "1" },
      {}
    ]) {
      expect(await matchCiSessionToken(await token(claims, { aud: AUD }), parsed.rows, getKey), JSON.stringify(claims)).toMatchObject({ ok: false })
    }
    // A token minted for production's audience does not sign in on staging.
    expect(await matchCiSessionToken(await token(HQ_CLAIMS), parsed.rows, getKey)).toMatchObject({ ok: false })
  })
})

// Cloudflare refuses a deploy whose text binding is over 5.1 kB (code 10054; staging run 46579421157, CI_SESSION_TRUST
// at 6.7 kB). Every deployed Worker's every var stays under it, with room.
describe("wrangler.jsonc vars", () => {
  const all = (JSON.parse(stripComments(wranglerText as string)) as { vars?: Record<string, string>; env: Record<string, { vars?: Record<string, string> }> })
  const sets: Array<[string, Record<string, string>]> = [["top", all.vars ?? {}], ...Object.entries(all.env).map(([n, e]) => [n, e.vars ?? {}] as [string, Record<string, string>])]
  it.each(sets)("%s: every var is under Cloudflare's 5.1 kB text-binding cap", (_name, vars) => {
    for (const [k, v] of Object.entries(vars)) expect(new TextEncoder().encode(typeof v === "string" ? v : JSON.stringify(v)).length, k).toBeLessThan(4800)
  })
})

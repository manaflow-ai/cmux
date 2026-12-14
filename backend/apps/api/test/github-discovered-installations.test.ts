import { describe, expect, it } from "vitest"
import { fakeGitHub, inDO, ok, testEnv } from "./github-token-support.ts"
import { call, mirroredTeam } from "./team-stack-support.ts"
import { worker } from "./cloud-bind-support.ts"

/**
 * cmux#66109: the person installed the cmux GitHub App on their own account and linked it in cmux (installation 99 on
 * acme here, as 185972505 on austinywang), and the same App is installed, with all repositories, on an organization
 * they belong to (installation 77 on orgco, as 185681309 on manaflow-ai) by an install no cmux Connect callback ever
 * saw (GitHub's own page, another owner of the organization, or while another team was selected). Before: the
 * machine's git got `policy.denied owner_not_connected` for every orgco repository and the folder menu listed only
 * acme's. Now the API asks GitHub, with the person's own authorization (stored at link time), which installations
 * they reach, and links the missing one for them: the mint, the status and the repository list all see it.
 */
const get = async (path: string, bearer: string) => {
  const res = await worker.fetch(`https://api.test${path}`, { headers: { authorization: `Bearer ${bearer}` } })
  return { status: res.status, body: (await res.json()) as any }
}
const mint = async (bearer: string, body: unknown) => {
  const res = await worker.fetch("https://api.test/v1/integrations/github/token", { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` }, body: JSON.stringify(body) })
  return { status: res.status, body: (await res.json()) as any }
}
const ops = (bearer: string, team: string, op: string, params: unknown) => call(bearer, "/v1/ops", { op, params, idempotency_key: crypto.randomUUID(), origin: "cli" }, team)
const ORG_PERMISSIONS = { contents: "write", pull_requests: "write", issues: "write", metadata: "read" }

/** The fake GitHub with the person's authorization expiring (a refresh token is stored) and a second installation, 77 on orgco. */
const twoInstallations = (gh: ReturnType<typeof fakeGitHub>, opts: { orgInstalled: boolean }) => {
  let n = 0
  gh.routes["https://github.com/login/oauth/access_token"] = () => ok({ access_token: "ghu_person", refresh_token: "ghr_person", expires_in: 28800, refresh_token_expires_in: 15811200 })
  gh.routes["https://api.github.com/user/installations/77/repositories"] = () => ok({ repositories: [{ full_name: "orgco/private-app" }, { full_name: "orgco/infra" }] })
  const acme = { id: 99, account: { login: "acme", type: "User" }, permissions: { contents: "write", pull_requests: "write", issues: "write", workflows: "write", metadata: "read" } }
  const orgco = { id: 77, account: { login: "orgco", type: "Organization" }, permissions: ORG_PERMISSIONS }
  // Kept in a function so a test can install the App on orgco after the link.
  gh.routes["https://api.github.com/user/installations"] = () => ok({ installations: opts.orgInstalled ? [acme, orgco] : [acme] })
  gh.routes["https://api.github.com/app/installations/77/access_tokens"] = (_req, body) =>
    ok({ token: `ghs_org_${++n}`, expires_at: new Date(Date.now() + 3600_000).toISOString(), permissions: { ...(JSON.parse(body || "{}") as { permissions?: object }).permissions, metadata: "read" } }, 201)
  gh.routes["https://api.github.com/app/installations/77"] = () => ok({ id: 77, account: { login: "orgco", type: "Organization" }, permissions: {} })
  // The fake matches the first route that prefixes the URL: the list of installations and GET /user go after the
  // per-installation repository routes.
  for (const prefix of ["https://api.github.com/user/installations", "https://api.github.com/user"]) {
    const route = gh.routes[prefix]!
    delete gh.routes[prefix]
    gh.routes[prefix] = route
  }
}

/** Links installation 99 (acme) in `team` through the Connect callback, as the person; returns the fake GitHub. */
const link = async (bearer: string, team: string, opts: { orgInstalled: boolean }) => {
  const gh = fakeGitHub()
  twoInstallations(gh, opts)
  await inDO(testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(team)), async (instance) => {
    instance.http = gh.http
    // Each test starts with no discovery remembered (a fresh object would have none).
    instance.ghDiscovery?.clear()
    instance.ghRepoRefresh?.clear()
  })
  const connect = await ops(bearer, team, "integration.connect", { provider: "github", sharing: "private" })
  expect(connect.body.ok, JSON.stringify(connect.body)).toBe(true)
  const state = new URL(connect.body.value.authorize_url).searchParams.get("state")!
  const done = await ops(bearer, team, "integration.complete", { state, code: "c", installation_id: "99", setup_action: "install" })
  expect(done.body, JSON.stringify(done.body)).toMatchObject({ ok: true, value: { status: "active", account: { name: "acme" } } })
  return gh
}

describe("GitHub App installations the person reaches on GitHub serve their Cloud machines without a Connect (cmux#66109)", { timeout: 60_000 }, () => {
  it("an organization's installation never connected in cmux mints, reports and lists for the person", async () => {
    const t = await mirroredTeam("AUSTIN")
    const gh = await link(t.token, t.team, { orgInstalled: true })

    // The machine's git asks for an orgco repository: before, 403 owner_not_connected (the reporter's Cloud chat).
    const token = await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "write" } })
    expect(token.status, JSON.stringify(token.body)).toBe(200)
    expect(token.body).toMatchObject({ repo: "orgco/private-app", permissions: { contents: "write" } })
    expect(gh.mints().map((m) => m.url)).toEqual(["https://api.github.com/app/installations/77/access_tokens"])
    // Proved with the person's own GitHub authorization, as the Connect callback proves an installation.
    expect(gh.calls.some((c) => c.url.startsWith("https://api.github.com/user/installations?") && c.auth === "Bearer ghu_person")).toBe(true)

    // The linked connection is the person's own: active, private, on orgco, with the repositories they can see.
    const listed = await call(t.token, "/v1/read", { op: "integration.list", params: {} }, t.team)
    const conns = (listed.body.value.connections as Array<any>).filter((c) => c.provider === "github")
    const org = conns.find((c) => c.account?.name === "orgco")
    expect(org).toMatchObject({ status: "active", sharing: "private", account: { key: "github:installation:77" } })

    // A repository orgco's installation does not give the person is still refused.
    const outside = await mint(t.token, { team: t.team, repo: "orgco/secret", permissions: { contents: "read" } })
    expect(outside.status).toBe(403)
    expect(outside.body.error).toMatchObject({ code: "policy.denied", reason: "repo_not_granted" })

    // The folder menu's repositories cover both installations.
    gh.routes["https://api.github.com/installation/repositories"] = (req) => {
      const auth = req.headers.get("authorization") ?? ""
      const repos = auth.includes("ghs_org")
        ? [{ full_name: "orgco/private-app", private: true }, { full_name: "orgco/infra", private: true }]
        : [{ full_name: "acme/web", private: true }, { full_name: "acme/api", private: true }]
      return ok({ total_count: repos.length, repositories: repos })
    }
    gh.routes["https://api.github.com/app/installations/77/access_tokens"] = (_req, body) =>
      ok({ token: "ghs_org_list", expires_at: new Date(Date.now() + 3600_000).toISOString(), permissions: { ...(JSON.parse(body || "{}") as { permissions?: object }).permissions, metadata: "read" } }, 201)
    const repos = await get(`/v1/integrations/github/repos?team=${t.team}`, t.token)
    expect(repos.status, JSON.stringify(repos.body)).toBe(200)
    expect(repos.body.repos.map((r: any) => r.full_name).sort()).toEqual(["acme/api", "acme/web", "orgco/infra", "orgco/private-app"])
  })

  it("an installation made after the link serves the next ask, and an App not installed on the owner stays owner_not_connected", async () => {
    const t = await mirroredTeam("AUSTIN")
    const opts = { orgInstalled: false }
    const gh = await link(t.token, t.team, opts)

    // Not installed on orgco: GitHub names no installation there, the refusal stands, nothing is linked.
    const before = await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "read" } })
    expect(before.status).toBe(403)
    expect(before.body.error).toMatchObject({ code: "policy.denied", reason: "owner_not_connected" })
    expect(gh.mints().length).toBe(0)

    // An owner installs the App on orgco on GitHub's own page. Within the discovery interval the API asks GitHub again.
    opts.orgInstalled = true
    await inDO(testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(t.team)), async (instance) => void instance.ghDiscovery.clear())
    const after = await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "read" } })
    expect(after.status, JSON.stringify(after.body)).toBe(200)
  })

  it("a person with no stored GitHub authorization keeps the refusal (nothing is linked without their proof)", async () => {
    const t = await mirroredTeam("AUSTIN")
    const gh = await link(t.token, t.team, { orgInstalled: true })
    // The App's user tokens do not expire: GitHub gave no refresh token, so the API stored no authorization to ask with.
    await inDO(testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(t.team)), async (instance) => {
      instance.ctx.storage.sql.exec(`DELETE FROM github_user_tokens`)
      instance.ghDiscovery.clear()
    })
    const { resetUserTokensForTest } = await import("../src/integrations/github-user-tokens.ts")
    resetUserTokensForTest()
    const refused = await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "read" } })
    expect(refused.status).toBe(403)
    expect(refused.body.error).toMatchObject({ code: "policy.denied", reason: "owner_not_connected" })
    expect(gh.mints().length).toBe(0)
  })

  it("a repository added to the person's installation after the link (or the installation switched to all repositories) mints", async () => {
    const t = await mirroredTeam("AUSTIN")
    const gh = await link(t.token, t.team, { orgInstalled: false })
    // The link recorded acme/web and acme/api; the person then gives the installation acme/new as well, through a
    // change GitHub's webhook does not credit to them (another admin, or All repositories).
    expect((await mint(t.token, { team: t.team, repo: "acme/new", permissions: { contents: "read" } })).status).toBe(403)
    gh.routes["https://api.github.com/user/installations/99/repositories"] = () => ok({ repositories: [{ full_name: "acme/web" }, { full_name: "acme/api" }, { full_name: "acme/new" }] })
    await inDO(testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(t.team)), async (instance) => void instance.ghRepoRefresh.clear())
    const minted = await mint(t.token, { team: t.team, repo: "acme/new", permissions: { contents: "read" } })
    expect(minted.status, JSON.stringify(minted.body)).toBe(200)
    expect(minted.body).toMatchObject({ repo: "acme/new" })
  })

  it("the repository picker's first page lists an organization's installation before any mint", async () => {
    const t = await mirroredTeam("AUSTIN")
    const gh = await link(t.token, t.team, { orgInstalled: true })
    gh.routes["https://api.github.com/installation/repositories"] = (req) => {
      const repos = (req.headers.get("authorization") ?? "").includes("ghs_org")
        ? [{ full_name: "orgco/private-app", private: true }, { full_name: "orgco/infra", private: true }]
        : [{ full_name: "acme/web", private: true }, { full_name: "acme/api", private: true }]
      return ok({ total_count: repos.length, repositories: repos })
    }
    const repos = await get(`/v1/integrations/github/repos?team=${t.team}`, t.token)
    expect(repos.status, JSON.stringify(repos.body)).toBe(200)
    expect(repos.body.repos.map((r: any) => r.full_name).sort()).toEqual(["acme/api", "acme/web", "orgco/infra", "orgco/private-app"])
  })

  it("a discovered connection the person disconnects is not linked again", async () => {
    const t = await mirroredTeam("AUSTIN")
    const gh = await link(t.token, t.team, { orgInstalled: true })
    expect((await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "read" } })).status).toBe(200)
    const listed = await call(t.token, "/v1/read", { op: "integration.list", params: {} }, t.team)
    const org = (listed.body.value.connections as Array<any>).find((c) => c.provider === "github" && c.account?.name === "orgco")
    const revoked = await ops(t.token, t.team, "integration.revoke", { connection: org.id })
    expect(revoked.body.ok, JSON.stringify(revoked.body)).toBe(true)
    await inDO(testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(t.team)), async (instance) => void instance.ghDiscovery.clear())
    const mints = gh.mints().length
    const refused = await mint(t.token, { team: t.team, repo: "orgco/private-app", permissions: { contents: "read" } })
    expect(refused.status).toBe(403)
    expect(refused.body.error).toMatchObject({ code: "policy.denied", reason: "owner_not_connected" })
    expect(gh.mints().length).toBe(mints)
    const after = await call(t.token, "/v1/read", { op: "integration.list", params: {} }, t.team)
    expect((after.body.value.connections as Array<any>).filter((c) => c.provider === "github" && c.account?.name === "orgco" && c.status === "active").length).toBe(0)
  })
})

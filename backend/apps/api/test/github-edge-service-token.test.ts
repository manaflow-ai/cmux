import { exports } from "cloudflare:workers"
import { beforeEach, describe, expect, it } from "vitest"
import { mintAccessToken } from "../src/auth.ts"
import { edgeGithubToken, handleGithubToken } from "../src/integrations/github-token-route.ts"
import { resetUserTokensForTest, storeUserGrant } from "../src/integrations/github-user-tokens.ts"
import { signedInWithInstall } from "./cloud-bind-support.ts"
import { inDO, linkGitHub, ok, policy, read, testEnv } from "./github-token-support.ts"
import { fireAlarm } from "./setup/alarm.ts"

/**
 * The platform edge's GitHub token mint without a platform-held signing key (MachineEdgeSignin.githubToken,
 * github-token-route.ts edgeGithubToken): every gate of the vmSelf edge path, the edge must carry the machine, and a
 * guest-minted bearer still never gets a GitHub token.
 */
const MACHINE = `vm_${"4".repeat(20)}`, OTHER_MACHINE = `vm_${"5".repeat(20)}`

const setup = async (sub: string, linkSetup?: Parameters<typeof linkGitHub>[2]) => {
  const a = await signedInWithInstall(sub, "cli")
  const { gh } = await linkGitHub(a.session, a.team, linkSetup)
  const userDO = testEnv.USER_DO.get(testEnv.USER_DO.idFromName(a.user))
  const edit = (f: (s: any) => void) => inDO(userDO, async (i) => f(i.boundEngine.currentState))
  const vmInstall = async (classes: Array<string> = ["vm-self"], extra: Record<string, unknown> = {}) => {
    const id = `inst_vm${crypto.randomUUID().replace(/-/g, "").slice(0, 18)}`, grant = `grant_${crypto.randomUUID().replace(/-/g, "").slice(0, 20)}`
    await edit((s) => {
      s.installs[id] = { ...s.installs[a.install], id, kind: "vm", grant, revoked_at: null, bound_team: a.team, bound_machine: MACHINE, ...extra }
      s.grants[grant] = { id: grant, grantee: id, op_classes: classes, approval: "none", expires_at: null, revoked_at: null, created_from: "install" }
    })
    return { install: id, grant }
  }
  // cmux-platform's cloud.vm.self.get over PLATFORM: the install's own live machine, and whether its edge carries it.
  const live = new Set([MACHINE]), edged = new Set([MACHINE])
  const reads: Array<string> = []
  const PLATFORM = { fetch: async (req: Request) => {
    const { op, params } = (await req.json()) as { op: string; params: { machine?: string } }
    reads.push(op)
    return op === "cloud.vm.self.get" && live.has(params.machine ?? "") && /^Bearer ./.test(req.headers.get("authorization") ?? "")
      ? Response.json({ op, value: { machine: { id: params.machine }, ...(edged.has(params.machine ?? "") ? { platform_edge: true } : {}) }, stream: "cloud:t", revision: "cloud:1" })
      : Response.json({ _tag: "Forbidden", code: "auth.forbidden", message: "not this machine" }, { status: 403 })
  } }
  const env = { ...testEnv, PLATFORM } as any
  return { a, gh, edit, vmInstall, live, edged, reads, env }
}

beforeEach(() => resetUserTokensForTest())

describe("edge service GitHub token", { timeout: 60_000 }, () => {
  it("mints for an edge machine's live vm install under its grant, and the reply is the /token answer", async () => {
    const t = await setup("gh-edge-svc-ok")
    const vm = await t.vmInstall()
    const r = await edgeGithubToken(t.env, { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, sso_team: null, repo: "acme/web", permissions: { contents: "write" } })
    expect(r.status, JSON.stringify(r.body)).toBe(200)
    expect(r.body).toMatchObject({ repo: "acme/web", permissions: { contents: "write" } })
    expect(typeof (r.body as any).token).toBe("string")
    expect(t.reads).toContain("cloud.vm.self.get")
    // Outside the team's allowlist and connection: refused as /token refuses it.
    const unlinked = await edgeGithubToken(t.env, { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, repo: "acme/unlinked", permissions: { contents: "read" } })
    expect([unlinked.status, JSON.stringify(unlinked.body).includes("ghs_")]).toEqual([403, false])
  })

  it("refuses a machine the edge does not carry, a gone machine, another machine, a dead install or grant, and a bad request", async () => {
    const t = await setup("gh-edge-svc-refuse")
    const vm = await t.vmInstall()
    const ask = (over: Record<string, unknown> = {}) => edgeGithubToken(t.env, { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, repo: "acme/web", permissions: { contents: "read" }, ...over } as any)
    const code = async (over: Record<string, unknown> = {}) => {
      const r = await ask(over)
      expect(JSON.stringify(r.body).includes("ghs_")).toBe(r.status === 200)
      return r.status === 200 ? "ok" : `${r.status} ${(r.body as any).error.code}`
    }
    expect(await code()).toBe("ok")
    // Edge-only: a machine whose platform edge does not carry it gets nothing from the service mint.
    t.edged.delete(MACHINE)
    expect(await code()).toBe("403 auth.forbidden")
    t.edged.add(MACHINE)
    // vmGate: no longer the install's live machine.
    t.live.delete(MACHINE)
    expect(await code()).toBe("403 auth.forbidden")
    t.live.add(MACHINE)
    expect(await code({ machine: OTHER_MACHINE })).toBe("403 auth.forbidden")
    expect(await code({ team: "team_" + "9".repeat(20) })).toBe("403 auth.forbidden")
    expect(await code({ creator: "user_99999999999999999999" })).toBe("403 auth.forbidden")
    expect(await code({ install: t.a.install })).toBe("403 auth.forbidden")
    expect(await code({ team: "not-a-team" })).toBe("400 request.invalid")
    expect(await code({ permissions: {} })).toBe("400 request.invalid")
    expect(await code({ repo: 7 })).toBe("400 request.invalid")
    const noSelf = await t.vmInstall(["read"])
    expect(await code(noSelf)).toBe("403 auth.forbidden")
    // An install registered under SSO: the platform's copy must name the same team.
    const sso = await t.vmInstall(["vm-self"], { sso_team: "team_" + "1".repeat(20) })
    expect(await code({ ...sso, sso_team: "team_" + "2".repeat(20) })).toBe("403 auth.forbidden")
    expect(await code({ ...sso, sso_team: null })).toBe("403 auth.forbidden")
    await t.edit((s) => { s.grants[vm.grant] = { ...s.grants[vm.grant], expires_at: Date.now() - 1 } })
    expect(await code()).toBe("403 auth.forbidden")
    await t.edit((s) => { s.grants[vm.grant] = { ...s.grants[vm.grant], expires_at: null }; s.installs[vm.install] = { ...s.installs[vm.install], revoked_at: 1 } })
    expect(await code()).toBe("403 auth.forbidden")
  })

  it("a guest-minted bearer still never gets a GitHub token on an edge machine", async () => {
    const t = await setup("gh-edge-svc-guest")
    const vm = await t.vmInstall()
    // The guest's own bearer (edge sign-in or its install key: never the `edge` claim) on /token and the seam.
    const guestIn = async (envIn: any) => (await mintAccessToken(envIn, { user: t.a.user, team: t.a.team, install: vm.install, grant: vm.grant, vm: true })).token
    const guest = await guestIn(testEnv)
    for (const sub of ["token", "machine-token"]) {
      // The machine-only seam answers only in a deployed environment; a token's issuer names its environment.
      const envIn = sub === "machine-token" ? { ...t.env, ENVIRONMENT: "production" } : t.env
      const res = await handleGithubToken(new Request(`https://api.test/v1/integrations/github/${sub}`, { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${await guestIn(envIn)}` }, body: JSON.stringify({ team: t.a.team, repo: "acme/web", permissions: { contents: "read" } }) }), envIn, sub)
      const text = await res.text()
      expect([sub, res.status, JSON.parse(text).error.code, text.includes("ghs_")]).toEqual([sub, 403, "github.edge_only", false])
    }
    // The service mint is no HTTP route: the public path set is unchanged.
    const res = await (exports as any).default.fetch(new Request("https://api.test/v1/integrations/github/edge-token", { method: "POST", headers: { authorization: `Bearer ${guest}` }, body: "{}" }))
    expect(res.status).toBe(404)
  })

  it("is on the MachineEdgeSignin entrypoint, and answers without a token when the platform is not bound", async () => {
    const t = await setup("gh-edge-svc-entry")
    const vm = await t.vmInstall()
    const r = await (exports as any).MachineEdgeSignin.githubToken({ team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, repo: "acme/web", permissions: { contents: "read" } })
    // The test Worker binds no PLATFORM: vmGate cannot read the machine, so it retries and mints nothing.
    expect([r.status, r.body.error.code, JSON.stringify(r).includes("ghs_")]).toEqual([503, "integration.unavailable", false])
  })

  it("edge-only as_user returns the linking user's token with seamless refresh, force_refresh, and app-token fallback", async () => {
    let refreshCount = 0
    const t = await setup("gh-edge-as-user", (gh) => {
      gh.routes["https://github.com/login/oauth/access_token"] = (_req, body) => {
        const params = new URLSearchParams(body)
        if (params.get("grant_type") === "refresh_token") {
          refreshCount++
          if (params.get("refresh_token") === "ghr_initial") {
            return ok({ access_token: "ghu_refreshed_1", refresh_token: "ghr_rotated_1", expires_in: 28800, refresh_token_expires_in: 15811200 })
          }
          if (params.get("refresh_token") === "ghr_rotated_1") {
            return ok({ access_token: "ghu_refreshed_2", refresh_token: "ghr_rotated_2", expires_in: 28800, refresh_token_expires_in: 15811200 })
          }
          return ok({ error: "bad_refresh_token" })
        }
        return ok({ access_token: "ghu_initial", refresh_token: "ghr_initial", expires_in: 28800, refresh_token_expires_in: 15811200 })
      }
    })
    const vm = await t.vmInstall()
    const base = { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, sso_team: null, repo: "acme/web", permissions: { contents: "write" as const } }

    // Default (without as_user): scoped installation token (actor: "app").
    const asApp = await edgeGithubToken(t.env, base)
    expect(asApp.status).toBe(200)
    expect(asApp.body).toMatchObject({ actor: "app", repo: "acme/web", permissions: { contents: "write" } })
    expect((asApp.body as any).token).toMatch(/^ghs_/)

    // With as_user: true: returns linking user's ghu_ token (actor: "user"), passing all gates.
    const first = await edgeGithubToken(t.env, { ...base, as_user: true })
    expect(first.status, JSON.stringify(first.body)).toBe(200)
    expect(first.body).toMatchObject({ token: "ghu_initial", actor: "user", repo: "acme/web", permissions: { contents: "write" } })
    expect(/^[0-9a-f]{16}$/.test((first.body as any).token_id)).toBe(true)
    expect(refreshCount).toBe(0)

    // When cached user access token is near expiry (< 10 min left), seamlessly refreshes using KMS-sealed ghr_.
    const connId = (first.body as any).connection_id as string
    const connDO = testEnv.CONNECTION_DO.get(testEnv.CONNECTION_DO.idFromName(t.a.team))
    await inDO(connDO, async (instance) => {
      const now = Date.now()
      await storeUserGrant(instance.ctx.storage.sql, instance.env, instance.http, connId, t.a.user, {
        access_token: "ghu_expiring",
        refresh_token: "ghr_initial",
        expires_at: now + 5 * 60_000,
        refresh_expires_at: now + 180 * 86400_000,
      }, now)
    })
    const refreshed = await edgeGithubToken(t.env, { ...base, as_user: true })
    expect(refreshed.status).toBe(200)
    expect(refreshed.body).toMatchObject({ token: "ghu_refreshed_1", actor: "user" })
    expect(refreshCount).toBe(1)

    // force_refresh: true (e.g. after upstream 401 on PlatformEdge) bypasses the fresh in-memory cache and rotates ghr_.
    const forced = await edgeGithubToken(t.env, { ...base, as_user: true, force_refresh: true })
    expect(forced.status).toBe(200)
    expect(forced.body).toMatchObject({ token: "ghu_refreshed_2", actor: "user" })
    expect(refreshCount).toBe(2)

    // If refresh fails (bad_refresh_token) with force_refresh: true, seamlessly falls back to a FRESH installation token.
    const mintsBefore = t.gh.mints().length
    const fallback = await edgeGithubToken(t.env, { ...base, as_user: true, force_refresh: true })
    expect(fallback.status).toBe(200)
    expect(fallback.body).toMatchObject({ actor: "app", repo: "acme/web" })
    expect((fallback.body as any).token).toMatch(/^ghs_/)
    expect((fallback.body as any).token).not.toBe((asApp.body as any).token)
    expect(t.gh.mints().length).toBe(mintsBefore + 1)

    // Audit records never leak any raw token (ghu_, ghr_, or ghs_).
    let audit: Array<any> = []
    for (let i = 0; i < 10; i++) {
      await fireAlarm(connDO)
      audit = ((await read(t.a.session, "team.audit.list", {})).body.value?.entries ?? []).filter((e: any) => e.op === "team.github.token_minted")
      if (audit.some((e) => e.detail.token_id === (first.body as any).token_id)) break
    }
    const auditJson = JSON.stringify(audit)
    expect(audit.some((e) => e.detail.token_id === (first.body as any).token_id)).toBe(true)
    expect(auditJson).not.toContain("ghu_")
    expect(auditJson).not.toContain("ghr_")
    expect(auditJson).not.toContain("ghs_")
  })

  it("as_user enforces all repo, allowlist, workflow, SSO, and edge-only gates and is never honored on HTTP routes", async () => {
    const t = await setup("gh-edge-as-user-gates", (gh) => {
      gh.routes["https://github.com/login/oauth/access_token"] = () =>
        ok({ access_token: "ghu_secret_user", refresh_token: "ghr_secret_user", expires_in: 28800, refresh_token_expires_in: 15811200 })
    })
    const vm = await t.vmInstall()
    const ask = (over: Record<string, unknown> = {}) =>
      edgeGithubToken(t.env, { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, sso_team: null, repo: "acme/web", permissions: { contents: "write" }, as_user: true, ...over } as any)

    // Unlinked repo: refused BEFORE user token lookup; never leaks ghu_.
    const unlinked = await ask({ repo: "acme/unlinked" })
    expect([unlinked.status, JSON.stringify(unlinked.body).includes("ghu_")]).toEqual([403, false])

    // workflows: write without allow_workflows policy: refused BEFORE user token; never leaks ghu_.
    const wf = await ask({ permissions: { workflows: "write" } })
    expect([wf.status, (wf.body as any).error.reason, JSON.stringify(wf.body).includes("ghu_")]).toEqual([403, "workflows_not_allowed", false])

    // Not on platform_edge: refused; never leaks ghu_.
    t.edged.delete(MACHINE)
    const noEdge = await ask()
    expect([noEdge.status, JSON.stringify(noEdge.body).includes("ghu_")]).toEqual([403, false])
    t.edged.add(MACHINE)

    // Bad as_user / force_refresh types: 400.
    expect((await ask({ as_user: "yes" })).status).toBe(400)
    expect((await ask({ force_refresh: 1 })).status).toBe(400)

    // Allowlist excludes acme/web: refused; never leaks ghu_.
    await policy(t.a.session, t.a.team, { github: { repo_allowlist: ["acme/api"] } })
    const notAllowed = await ask({ repo: "acme/web" })
    expect([notAllowed.status, (notAllowed.body as any).error.reason, JSON.stringify(notAllowed.body).includes("ghu_")]).toEqual([403, "repo_not_allowed", false])

    // Allowed repo passes and gets ghu_secret_user.
    const okApi = await ask({ repo: "acme/api" })
    expect(okApi.status).toBe(200)
    expect(okApi.body).toMatchObject({ token: "ghu_secret_user", actor: "user", repo: "acme/api" })

    // workflows: write allowed only once team policy explicitly enables allow_workflows.
    await policy(t.a.session, t.a.team, { github: { allow_workflows: true, repo_allowlist: ["acme/api"] } })
    const wfAllowed = await ask({ repo: "acme/api", permissions: { workflows: "write" } })
    expect(wfAllowed.status).toBe(200)
    expect(wfAllowed.body).toMatchObject({ token: "ghu_secret_user", actor: "user" })

    // HTTP /v1/integrations/github/token and /machine-token NEVER accept as_user or force_refresh (400 request.invalid),
    // and never return ghu_ even for a valid session or edge-claimed bearer over HTTP.
    const edgeBearer = (await mintAccessToken(t.env, { user: t.a.user, team: t.a.team, install: vm.install, grant: vm.grant, vm: true, edge: true })).token
    for (const sub of ["token", "machine-token"] as const) {
      const envIn = sub === "machine-token" ? { ...t.env, ENVIRONMENT: "production" } : t.env
      const bearer = sub === "machine-token"
        ? (await mintAccessToken(envIn, { user: t.a.user, team: t.a.team, install: vm.install, grant: vm.grant, vm: true, edge: true })).token
        : edgeBearer
      const rejected = await handleGithubToken(
        new Request(`https://api.test/v1/integrations/github/${sub}`, {
          method: "POST",
          headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` },
          body: JSON.stringify({ team: t.a.team, repo: "acme/api", permissions: { contents: "read" }, as_user: true }),
        }),
        envIn,
        sub,
      )
      const text = await rejected.text()
      expect([sub, rejected.status, JSON.parse(text).error.code, text.includes("ghu_")]).toEqual([sub, 400, "request.invalid", false])

      // Without as_user over HTTP, always returns installation token (actor: "app"), never ghu_.
      const normal = await handleGithubToken(
        new Request(`https://api.test/v1/integrations/github/${sub}`, {
          method: "POST",
          headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` },
          body: JSON.stringify({ team: t.a.team, repo: "acme/api", permissions: { contents: "read" } }),
        }),
        envIn,
        sub,
      )
      const normalJson = (await normal.json()) as any
      expect([sub, normal.status, normalJson.actor, String(normalJson.token).startsWith("ghs_")]).toEqual([sub, 200, "app", true])
    }
  })

  it("falls back to scoped installation token when no user refresh token is stored", async () => {
    // Default fakeGitHub returns only { access_token: "ghu_user" } without refresh_token, so nothing is stored.
    const t = await setup("gh-edge-no-refresh")
    const vm = await t.vmInstall()
    const r = await edgeGithubToken(t.env, { team: t.a.team, machine: MACHINE, creator: t.a.user, ...vm, sso_team: null, repo: "acme/web", permissions: { contents: "write" }, as_user: true })
    expect(r.status).toBe(200)
    expect(r.body).toMatchObject({ actor: "app", repo: "acme/web" })
    expect((r.body as any).token).toMatch(/^ghs_/)
  })
})

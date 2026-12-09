import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { API, ENV, MIN, PKCS1_PEM, WEB, fakeGitHost, fakeGithub, keys } from "./fake-github.ts";
import { git, makeRepo } from "./repo-fixture.ts";
import { machinesLifecycleFeature } from "../server/control/src/features/machines-lifecycle.ts";
import { repos, resolveRepo } from "../server/control/src/features/repos.ts";
import type { CreateThreadRequest, MachineInfo, ThreadInfo, ToMachine } from "@cloud-ts/protocol";
import { applyGitIdentity, findGitProxies, githubPaths, installGithubWiring, wireGitProxies } from "../apps/machine/src/ext/github.ts";
import { removeDir, tempDir } from "./tmp.ts";
import {
  GITHUB_NS,
  type GithubConnectResponse,
  type GithubMachineStatus,
  type GithubRepoStatus,
  type GithubReposResponse,
  type GithubStatus,
  type GithubThreadOptions,
  type GithubThreadStatus,
  cleanGitIdentity,
  isLocalNetGitUrl,
  parseRepoPath,
  portableGitRemote,
} from "@cloud-ts/protocol/ext/github";
import { type GithubTokenSource, GithubError, githubFeature, pkcs8FromPem } from "../server/control/src/features/github.ts";
import type { FeatureCtx, RouteHandler, RouteRequest } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { BunSql } from "../server/control/src/sql.ts";


// ---------- the feature alone, on an in-memory database ----------

function harness(env: Record<string, string | undefined> = ENV, tokenSource?: GithubTokenSource) {
  let nowMs = Date.parse("2026-12-01T00:00:00Z");
  const gh = fakeGithub(() => nowMs);
  const feature = githubFeature({ fetch: gh.fetch, now: () => nowMs, tokenSource });
  const threads = new Map<string, ThreadInfo>();
  const machines = new Map<string, MachineInfo>();
  const sent: { machineId: string; m: ToMachine }[] = [];
  const identities: { machineId: string; m: ToMachine }[] = [];
  const ctx = {
    sql: new BunSql(":memory:"),
    env,
    control: {
      getThread: (id: string) => threads.get(id),
      listThreads: () => [...threads.values()],
      getMachine: (id: string) => machines.get(id),
    },
    // The git identity goes beside the accounts: kept apart, so the tests of the accounts read as they did.
    sendToMachine: (machineId: string, m: ToMachine) => ((m.op === "ext" && m.type === "identity" ? identities : sent).push({ machineId, m }), true),
    requestMachine: async (machineId: string, ns: string, type: string, body: unknown) => {
      sent.push({ machineId, m: { op: "ext", ns, type, body } as ToMachine });
      return {};
    },
    routeTag: () => "",
    waitUntil: () => {},
  } as unknown as FeatureCtx;
  void feature.init!(ctx);
  const routes = feature.routes!(ctx);
  const call = async <T>(key: string, o: { url?: string; body?: unknown; params?: Record<string, string>; team?: string; accept?: string } = {}) => {
    const url = new URL(o.url ?? "http://cloud.test/x");
    const req = new Request(url, {
      method: key.split(" ")[0],
      body: o.body === undefined ? undefined : JSON.stringify(o.body),
      headers: o.accept === "" ? {} : { accept: o.accept ?? "application/json" },
    }) as RouteRequest;
    Object.defineProperty(req, "params", { value: o.params ?? {} });
    const r = routes[key]!;
    const handler: RouteHandler = typeof r === "function" ? r : r.handler;
    const principal = typeof r === "function" ? { kind: "user" as const, userId: "u1", teamId: o.team ?? "t1", role: "admin" as const } : null;
    const res = await handler(req, { principal, url });
    return { status: res.status, body: (await res.json().catch(() => null)) as T, res };
  };
  const connect = async (installationId: number, team = "t1") => {
    const c = await call<{ url: string; state: string }>("POST /v1/github/connect", { team });
    const code = installationId === 202 ? "good-code-202" : "good-code";
    return call<{ ok?: boolean; error?: string }>("GET /v1/github/callback", {
      url: `http://cloud.test/v1/github/callback?installation_id=${installationId}&setup_action=install&state=${c.body.state}&code=${code}`,
    });
  };
  const thread = (id: string, patch: Partial<ThreadInfo> = {}): ThreadInfo => {
    const t = {
      id,
      title: id,
      machineId: "m1",
      sessionId: `s_${id}`,
      agent: "echo",
      model: null,
      createdAt: 0,
      lastSeq: 0,
      status: "idle",
      marks: {},
      teamId: "t1",
      ...patch,
    } as ThreadInfo;
    threads.set(id, t);
    return t;
  };
  machines.set("m1", { id: "m1", name: "m1", size: "sm", state: "ready", driver: "local", createdAt: 0, lastActiveAt: 0, pooled: false, teamId: "t1" });
  return { gh, feature, ctx, call, connect, thread, sent, identities, advance: (ms: number) => (nowMs += ms), now: () => nowMs };
}

describe("github feature", () => {
  test("a PKCS#1 key signs an App JWT GitHub accepts", async () => {
    const h = harness();
    const der = pkcs8FromPem(PKCS1_PEM);
    expect(Buffer.from(der).equals(keys.privateKey.export({ type: "pkcs8", format: "der" }))).toBe(true);
    const c = await h.call<{ url: string; state: string }>("POST /v1/github/connect");
    expect(c.status).toBe(200); // the fake checked the signature, issuer and lifetime on GET /app
    expect(c.body.url).toBe(`${WEB}/apps/cmux-cloud-test/installations/new?state=${c.body.state}`);
  });

  test("a host's token source serves every token, with no App of this control plane", async () => {
    const asked: unknown[] = [];
    let answer: Awaited<ReturnType<GithubTokenSource>> = { token: "ghs_host", expiresAt: Date.parse("2026-12-01T01:00:00Z") };
    const h = harness({}, async (ask) => (asked.push(ask), answer));
    const s = await h.call<GithubStatus>("GET /v1/github/status");
    expect(s.body).toMatchObject({ configured: true, connected: true });
    h.thread("th1", { repo: { owner: "acme", name: "app" } });
    // A machine's ask names the machine, so the host mints for that machine's owner.
    const c = await h.feature.credentialFor({ teamId: "t1", repo: "acme/app", sessionId: "s_th1", machineId: "m1" });
    expect(c).toMatchObject({ token: "ghs_host", source: "app", repo: "acme/app" });
    expect(asked).toEqual([{ teamId: "t1", repo: "acme/app", sessionId: "s_th1", machineId: "m1" }]);
    // Kept until shortly before it ends, then asked again.
    await h.feature.credentialFor({ teamId: "t1", repo: "acme/app", machineId: "m1" });
    expect(asked).toHaveLength(1);
    h.advance(56 * 60_000);
    await h.feature.credentialFor({ teamId: "t1", repo: "acme/app", machineId: "m1" });
    expect(asked).toHaveLength(2);
    // A miss keeps the host's code and words.
    answer = { code: "not_connected", message: "connect GitHub in cmux" };
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/other", machineId: "m1" })).rejects.toMatchObject({ code: "not_connected", message: "connect GitHub in cmux" });
  });

  test("without App credentials it says so and mints nothing", async () => {
    const h = harness({});
    const s = await h.call<GithubStatus>("GET /v1/github/status");
    expect(s.body).toEqual({ configured: false, connected: false, appSlug: null, installations: [], pendingApproval: false });
    expect((await h.call("POST /v1/github/connect")).status).toBe(503);
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/app" })).rejects.toMatchObject({ code: "not_configured" });
    expect(h.gh.calls).toEqual([]);
  });

  test("connect: the callback stores the installation for the team that asked, once", async () => {
    const h = harness();
    const c = await h.call<{ state: string }>("POST /v1/github/connect", { body: { returnTo: "/app/settings" } });
    const cb = `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${c.body.state}&code=good-code`;
    expect((await h.call("GET /v1/github/callback", { url: cb.replace(c.body.state, "ghs_forged") })).status).toBe(400);
    expect((await h.call("GET /v1/github/callback", { url: cb.replace("101", "999") })).status).toBe(403); // person cannot see 999
    const ok = await h.call("GET /v1/github/callback", { url: cb, accept: "" });
    expect(ok.status).toBe(302);
    expect(ok.res.headers.get("location")).toBe("http://cloud.test/app/settings?github=connected");
    expect((await h.call("GET /v1/github/callback", { url: cb })).status).toBe(400); // a state works once

    const mine = await h.call<GithubStatus>("GET /v1/github/status");
    expect(mine.body.connected).toBe(true);
    expect(mine.body.installations).toMatchObject([{ id: 101, account: "acme", accountType: "Organization", repositorySelection: "all", connectedBy: "u1" }]);
    const theirs = await h.call<GithubStatus>("GET /v1/github/status", { team: "t2" });
    expect(theirs.body.installations).toEqual([]);
  });

  test("connect: an off-site returnTo is ignored, and a pending request stores nothing", async () => {
    const h = harness();
    const c = await h.call<{ state: string }>("POST /v1/github/connect", { body: { returnTo: "//evil.test/x" } });
    const r = await h.call("GET /v1/github/callback", { url: `http://cloud.test/v1/github/callback?setup_action=request&state=${c.body.state}`, accept: "" });
    expect(r.res.headers.get("location")).toBe("http://cloud.test/app/integrations?github=requested");
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.installations).toEqual([]);
  });

  test("connect with OAuth credentials: the person must be able to see the installation", async () => {
    const h = harness({ ...ENV, CLOUD_TS_GITHUB_APP_CLIENT_ID: "Iv1.client", CLOUD_TS_GITHUB_APP_CLIENT_SECRET: "shh" });
    const url = async (id: number, code?: string) => {
      const c = await h.call<{ state: string }>("POST /v1/github/connect");
      return `http://cloud.test/v1/github/callback?installation_id=${id}&setup_action=install&state=${c.body.state}${code ? `&code=${code}` : ""}`;
    };
    expect((await h.call("GET /v1/github/callback", { url: await url(101) })).status).toBe(403); // no code
    expect((await h.call("GET /v1/github/callback", { url: await url(101, "bad-code") })).status).toBe(403);
    expect((await h.call("GET /v1/github/callback", { url: await url(202, "good-code") })).status).toBe(403); // someone else's installation
    expect((await h.call("GET /v1/github/callback", { url: await url(101, "good-code") })).status).toBe(200);
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.installations.map((i) => i.id)).toEqual([101]);
  });

  test("repos: every page of every installation, filtered by q", async () => {
    const h = harness();
    await h.connect(101);
    await h.connect(202);
    const all = await h.call<GithubReposResponse>("GET /v1/github/repos");
    expect(all.body.repos).toHaveLength(124);
    expect(all.body.truncated).toBe(false);
    const q = await h.call<GithubReposResponse>("GET /v1/github/repos", { url: "http://cloud.test/v1/github/repos?q=DOT" });
    expect(q.body.repos).toEqual([{ owner: "octocat", name: "dotfiles", fullName: "octocat/dotfiles", private: true, defaultBranch: "main", installationId: 202, canPush: true }]);
    const one = await h.call<GithubReposResponse>("GET /v1/github/repos", { url: "http://cloud.test/v1/github/repos?installation_id=202" });
    expect(one.body.repos).toHaveLength(1);
    expect((await h.call<GithubReposResponse>("GET /v1/github/repos", { team: "t2" })).body.repos).toEqual([]);
  });

  test("an App token is minted for the one repo, reused while 15 minutes remain, then minted again", async () => {
    const h = harness();
    await h.connect(101);
    const a = await h.feature.credentialFor({ teamId: "t1", repo: "acme/app.git" });
    expect(a).toMatchObject({ source: "app", user: null, repo: "acme/app", expiresAt: h.now() + 60 * MIN });
    expect(a.token).toStartWith("ghs_101_app_"); // the fake names the repositories it was asked to scope to
    h.advance(44 * MIN);
    expect((await h.feature.credentialFor({ teamId: "t1", repo: "acme/app" })).token).toBe(a.token);
    h.advance(2 * MIN); // 14 minutes left
    const b = await h.feature.credentialFor({ teamId: "t1", repo: "acme/app" });
    expect(b.token).not.toBe(a.token);
    expect(h.gh.count("POST /app/installations/101/access_tokens")).toBe(2);
    expect((await h.feature.credentialFor({ teamId: "t1", repo: "acme/lib" })).token).toStartWith("ghs_101_lib_");
  });

  test("no token for a repo the App does not cover, another team, or a removed installation", async () => {
    const h = harness();
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/app" })).rejects.toMatchObject({ code: "not_connected" });
    await h.connect(101);
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/nope" })).rejects.toMatchObject({ code: "no_access" });
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "elsewhere/mine" })).rejects.toMatchObject({ code: "no_access" });
    await expect(h.feature.credentialFor({ teamId: "t2", repo: "acme/app" })).rejects.toMatchObject({ code: "not_connected" });
    await expect(h.feature.credentialFor({ teamId: null, repo: "acme/app" })).rejects.toBeInstanceOf(GithubError);
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "not a repo" })).rejects.toMatchObject({ code: "no_repo" });
    h.gh.installations.delete(101); // uninstalled on GitHub
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/app" })).rejects.toMatchObject({ code: "no_access" });
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.installations).toEqual([]);
  });

  test("status?refresh=1 and DELETE drop installations", async () => {
    const h = harness();
    await h.connect(101);
    await h.connect(202);
    h.gh.installations.delete(202);
    const s = await h.call<GithubStatus>("GET /v1/github/status", { url: "http://cloud.test/v1/github/status?refresh=1" });
    expect(s.body.installations.map((i) => i.id)).toEqual([101]);
    await h.call("DELETE /v1/github/installations/:id", { params: { id: "101" } });
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.connected).toBe(false);
  });

  test("App FIRST precedence: GitHub App wins when it covers the repo; Mac reverse proxy only as fallback when App does not cover it", async () => {
    const h = harness();
    await h.connect(101);
    const tApp = h.thread("a", { repo: { owner: "acme", name: "app" } });
    const tFallback = h.thread("fb", { repo: { owner: "elsewhere", name: "mine" } });
    const proxyBody = { proxy: { proxy: true, user: "octocat", host: "github.com" } };

    // App covers acme/app -> App wins over Mac proxy!
    const putApp = await h.call<GithubThreadStatus>("PUT /v1/github/threads/:id/login", { params: { id: "a" }, body: proxyBody });
    expect(putApp.status).toBe(200);
    expect(putApp.body).toEqual({ githubLogin: "carried", githubUser: "octocat", repo: "acme/app", source: "app", needs: null });

    // App does NOT cover elsewhere/mine -> falls back to Mac reverse proxy.
    const putFb = await h.call<GithubThreadStatus>("PUT /v1/github/threads/:id/login", { params: { id: "fb" }, body: proxyBody });
    expect(putFb.status).toBe(200);
    expect(putFb.body).toEqual({ githubLogin: "carried", githubUser: "octocat", proxy: true, repo: "elsewhere/mine", source: "login", needs: null });
    expect(h.sent.at(-1)).toEqual({
      machineId: "m1",
      m: { op: "ext", ns: GITHUB_NS, type: "proxy.session", body: { sessionId: tFallback.sessionId, repo: "elsewhere/mine", user: "octocat", host: "github.com", enabled: true } },
    });

    // Forgetting disables proxy and notifies the machine.
    const gone = await h.call<GithubThreadStatus>("DELETE /v1/github/threads/:id/login", { params: { id: "a" } });
    expect(gone.body).toEqual({ githubLogin: "not_carried", githubUser: null, repo: "acme/app", source: "app", needs: null });
    expect(h.sent.at(-1)).toEqual({ machineId: "m1", m: { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: tApp.sessionId } } });
    expect((await h.call("GET /v1/github/threads/:id", { params: { id: "a" }, team: "t2" })).status).toBe(404);
  });

  test("PUT /v1/github/threads/:id/login rejects raw tokens and accounts with HTTP 400; carry() strips legacy fields", async () => {
    const h = harness();
    h.thread("b", { repo: { owner: "acme", name: "app" } });
    const expected = { error: "raw GitHub tokens are not accepted; use Mac GitHub proxy or the cmux GitHub App" };

    const putToken = await h.call("PUT /v1/github/threads/:id/login", { params: { id: "b" }, body: { token: "ghp_person" } });
    expect(putToken.status).toBe(400);
    expect(putToken.body).toEqual(expected);

    const accounts = [{ host: "github.com", user: "octocat", token: "ghp_person", active: true }];
    const putAccounts = await h.call("PUT /v1/github/threads/:id/login", { params: { id: "b" }, body: { accounts } });
    expect(putAccounts.status).toBe(400);
    expect(putAccounts.body).toEqual(expected);

    // At the start: legacy token/accounts are stripped from the request and ignored.
    const s2 = h.thread("acc2", { repo: { owner: "elsewhere", name: "mine" } });
    const req = { agent: "echo", github: { token: "ghp_person", accounts } } as unknown as CreateThreadRequest & GithubThreadOptions;
    await h.feature.beforeSessionStart!({ thread: s2, machine: h.ctx.control.getMachine("m1")!, req }, h.ctx);
    expect(req.github).toEqual({});
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "acc2" } })).body).toMatchObject({
      githubLogin: "none",
      githubUser: null,
      source: null,
      needs: "not_connected",
    });
    expect(h.sent.some((x) => x.m.op === "ext" && x.m.type === "accounts")).toBe(false);
  });

  test("a repo's status for the picker: ready, not granted, not installed, pending approval; Connect for a repo opens the right page", async () => {
    const h = harness();
    const st = async (repo: string) => (await h.call<GithubRepoStatus>("GET /v1/github/repos/:owner/:name/status", { params: { owner: repo.split("/")[0]!, name: repo.split("/")[1]! } })).body;
    expect(await st("acme/app")).toMatchObject({ state: "not_connected" });
    // A member asked an organization owner: nothing is installed yet, and the team is told it waits on the owner.
    const c = await h.call<{ state: string }>("POST /v1/github/connect");
    const req = await h.call<{ result: string }>("GET /v1/github/callback", { url: `http://cloud.test/v1/github/callback?setup_action=request&state=${c.body.state}` });
    expect(req.body.result).toBe("requested");
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.pendingApproval).toBe(true);
    expect(await st("acme/app")).toMatchObject({ state: "pending_approval" });
    // The owner approved (GitHub returns with the same state).
    await h.call("GET /v1/github/callback", { url: `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${c.body.state}&code=good-code` });
    expect((await h.call<GithubStatus>("GET /v1/github/status")).body.pendingApproval).toBe(false);
    expect(await st("acme/app")).toEqual({ repo: "acme/app", state: "ready", source: "app", installationId: 101, url: null });
    expect(await st("acme/billing")).toEqual({ repo: "acme/billing", state: "not_granted", source: null, installationId: 101, url: `${WEB}/organizations/acme/settings/installations/101` });
    expect(await st("elsewhere/mine")).toMatchObject({ state: "not_installed", installationId: null });
    expect((await h.call("GET /v1/github/repos/:owner/:name/status", { params: { owner: "a b", name: "c" } })).status).toBe(400);
    // Connect for a repo: the owner's installation's configure page, or GitHub's install page.
    expect((await h.call<GithubConnectResponse>("POST /v1/github/connect", { body: { repo: "github:acme/billing" } })).body).toMatchObject({ kind: "configure", url: `${WEB}/organizations/acme/settings/installations/101` });
    expect((await h.call<GithubConnectResponse>("POST /v1/github/connect", { body: { repo: "elsewhere/mine" } })).body.url).toStartWith(`${WEB}/apps/cmux-cloud-test/installations/new?state=`);
    // The control-plane App check names why.
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/billing" })).rejects.toMatchObject({ code: "no_access", detail: "repo_not_granted" });
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "elsewhere/mine" })).rejects.toMatchObject({ code: "no_access", detail: "owner_not_installed" });
  });

  test("device sign-in routes are removed", () => {
    const h = harness({ ...ENV, CLOUD_TS_GITHUB_APP_CLIENT_ID: "Iv1.client" });
    const routes = h.feature.routes!(h.ctx);
    expect(routes["POST /v1/github/device"]).toBeUndefined();
    expect(routes["GET /v1/github/device/:pollId"]).toBeUndefined();
  });

  test("beforeSessionStart: non-secret metadata only (NEVER GIT_TOKEN in session env), and strips legacy tokens", async () => {
    const h = harness();
    await h.connect(101);
    const machine = h.ctx.control.getMachine("m1")!;
    const run = (thread: ThreadInfo, req: CreateThreadRequest & GithubThreadOptions) => h.feature.beforeSessionStart!({ thread, machine, req }, h.ctx);

    // No repo: no env, so the session keeps its warm harness. Legacy raw token is stripped and ignored.
    const plain = h.thread("p");
    const preq = { github: { token: "ghp_person" } } as unknown as CreateThreadRequest & GithubThreadOptions;
    expect(await run(plain, preq)).toBeUndefined();
    expect(preq.github).toEqual({});
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "p" } })).body).toMatchObject({ githubLogin: "none", githubUser: null });

    const app = h.thread("r", { repo: { owner: "acme", name: "lib" } });
    const appEnv = await run(app, { github: { login: "not_carried" } });
    expect(appEnv).toEqual({
      env: {
        GIT_TOKEN_USER: "x-access-token",
        GIT_TOKEN_HOST: "github.com",
        GIT_TOKEN_SOURCE: "app",
        GIT_TOKEN_EXPIRES_AT: String(h.now() + 60 * MIN),
        CLOUD_TS_GITHUB_SESSION: app.sessionId,
      },
    });
    expect(appEnv?.env?.GIT_TOKEN).toBeUndefined();
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "r" } })).body.githubLogin).toBe("not_carried");

    const own = h.thread("o", { repo: { owner: "elsewhere", name: "mine" } });
    const ownEnv = await run(own, { github: { proxy: { proxy: true, user: "octocat", host: "github.com" } } });
    expect(ownEnv).toEqual({
      env: { GIT_TOKEN_HOST: "github.com", GIT_TOKEN_SOURCE: "login", CLOUD_TS_GITHUB_PROXY: "1", CLOUD_TS_GITHUB_SESSION: own.sessionId },
    });
    expect(ownEnv?.env?.GIT_TOKEN).toBeUndefined();

    const none = h.thread("n", { repo: { owner: "elsewhere", name: "secret" } });
    expect(await run(none, {})).toBeUndefined();
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "n" } })).body).toEqual({
      githubLogin: "none",
      githubUser: null,
      repo: "elsewhere/secret",
      source: null,
      needs: "no_access",
    });
  });

  test("a machine's direct token request is ALWAYS refused with no_access and zero token", async () => {
    const h = harness();
    await h.connect(101);
    const t = h.thread("a", { repo: { owner: "acme", name: "app" } });
    const ask = (body: object) => {
      h.feature.onMachineExt!("m1", { op: "ext", ns: GITHUB_NS, type: "token", id: "q1", body }, h.ctx);
      const m = h.sent.pop()!.m as Extract<ToMachine, { op: "ext" }>;
      expect(m).toMatchObject({ ns: GITHUB_NS, type: "token.result", id: "q1" });
      return m.body as Record<string, unknown>;
    };
    const msg = "direct VM GitHub token minting has been removed; use transparent egress or Mac reverse proxy";
    expect(ask({ repo: "acme/lib" })).toEqual({ error: msg, code: "no_access", repo: "acme/lib" });
    expect(ask({ sessionId: t.sessionId, repo: "acme/app" })).toEqual({ error: msg, code: "no_access", repo: "acme/app" });
    expect(ask({})).toEqual({ error: msg, code: "no_access", repo: null });
  });

  test("the git identity: what the client names goes to the machine, and alone with no login", async () => {
    const h = harness();
    // No login at all: the identity alone is taken and sent.
    const t = h.thread("id1");
    const alone = await h.call<GithubThreadStatus>("PUT /v1/github/threads/:id/login", { params: { id: "id1" }, body: { identity: { name: "Ada Lovelace", email: "ada@example.test" } } });
    expect(alone.status).toBe(200);
    expect(alone.body.identity).toEqual({ name: "Ada Lovelace", email: "ada@example.test" });
    expect(h.identities.at(-1)).toEqual({ machineId: "m1", m: { op: "ext", ns: GITHUB_NS, type: "identity", body: { name: "Ada Lovelace", email: "ada@example.test" } } });
    expect(h.sent.length).toBe(0); // nothing of a login
    // Nothing at all is still refused.
    expect((await h.call("PUT /v1/github/threads/:id/login", { params: { id: "id1" }, body: {} })).status).toBe(400);
    // Name only with proxy metadata: sends the client-provided identity (no raw token lookup).
    const s2 = h.thread("id2");
    const req: CreateThreadRequest & GithubThreadOptions = { agent: "echo", github: { proxy: { proxy: true, user: "octocat", host: "github.com" }, identity: { name: "Octo Cat" } } };
    await h.feature.beforeSessionStart!({ thread: s2, machine: h.ctx.control.getMachine("m1")!, req }, h.ctx);
    expect(h.identities.at(-1)!.m).toMatchObject({ type: "identity", body: { name: "Octo Cat" } });
    // No identity from the client and no login: nothing is sent.
    const before = h.identities.length;
    await h.feature.beforeSessionStart!({ thread: h.thread("id3"), machine: h.ctx.control.getMachine("m1")!, req: { agent: "echo", github: { login: "none" } } as CreateThreadRequest }, h.ctx);
    expect(h.identities.length).toBe(before);
    // A later start of the same session (a resume) sends it again without the client naming it.
    await h.feature.beforeSessionStart!({ thread: t, machine: h.ctx.control.getMachine("m1")!, req: { agent: "echo" } }, h.ctx);
    expect(h.identities.at(-1)!.m).toMatchObject({ type: "identity", body: { name: "Ada Lovelace", email: "ada@example.test" } });
    // What git would not take on one line is dropped.
    expect(cleanGitIdentity({ name: "a\nb", email: "<x@y>" })).toBeUndefined();
    expect(cleanGitIdentity({ name: "  Ada  ", email: 7 })).toEqual({ name: "Ada" });
  });

  test("a clone URL only the person's computer reaches: a proxy in front of GitHub becomes GitHub's, anything else is refused", () => {
    expect(portableGitRemote("http://127.0.0.1:47380/github.com/acme/app.git")).toBe("https://github.com/acme/app.git");
    expect(portableGitRemote("http://localhost:8080/github.com/acme/app/")).toBe("https://github.com/acme/app.git");
    expect(portableGitRemote("http://127.0.0.1:47380/gitlab.com/acme/app.git")).toBe("http://127.0.0.1:47380/gitlab.com/acme/app.git");
    expect(portableGitRemote("https://github.com/acme/app.git")).toBe("https://github.com/acme/app.git");
    for (const u of ["http://127.0.0.1:47380/x/y.git", "https://localhost/x/y", "http://[::1]:9/x/y", "http://10.1.2.3/x/y.git", "ssh://git@192.168.1.4/x/y", "git@172.20.0.1:x/y.git", "http://169.254.169.254/x/y", "http://[fd00::1]/x/y"])
      expect([u, isLocalNetGitUrl(u)]).toEqual([u, true]);
    for (const u of ["https://github.com/x/y.git", "git@github.com:x/y.git", "file:///tmp/x", "https://172.32.0.1/x/y", "https://gitlab.example.test/x/y"]) expect([u, isLocalNetGitUrl(u)]).toEqual([u, false]);
    expect(resolveRepo({ url: "http://127.0.0.1:47380/github.com/acme/app.git" }, {})).toEqual({ url: "https://github.com/acme/app.git", owner: "acme", name: "app", ref: undefined });
    // A hosted deployment (its machines are elsewhere) says so; a control plane on the person's computer clones what that computer reaches.
    const hosted = { CLOUD_TS_REPO_REFUSE_LOCAL: "1" };
    expect(() => resolveRepo({ url: "http://127.0.0.1:47380/acme/app.git" }, hosted)).toThrow("only your computer reaches");
    expect(() => resolveRepo({ url: "http://10.0.0.8/acme/app.git" }, hosted)).toThrow("only your computer reaches");
    expect(resolveRepo({ url: "http://127.0.0.1:47380/github.com/acme/app.git" }, hosted).url).toBe("https://github.com/acme/app.git");
    expect(resolveRepo({ url: "http://127.0.0.1:47380/acme/app.git" }, {}).url).toBe("http://127.0.0.1:47380/acme/app.git");
    // The deployment's own git host may be in its network.
    expect(resolveRepo({ url: "http://127.0.0.1:47380/acme/app.git" }, { ...hosted, CLOUD_TS_REPO_URL_TEMPLATE: "http://127.0.0.1:47380/{owner}/{name}.git" }).url).toBe("http://127.0.0.1:47380/acme/app.git");
    expect(resolveRepo({ owner: "acme", name: "app" }, {}).url).toBe("https://github.com/acme/app.git");
  });

  test("parseRepoPath", () => {
    expect(parseRepoPath("acme/app.git")).toBe("acme/app");
    expect(parseRepoPath("/acme/app.git/info/lfs")).toBe("acme/app");
    expect(parseRepoPath("acme")).toBeNull();
    expect(parseRepoPath("acme/a b")).toBeNull();
  });
});

// ---------- the machine side, end to end on a local machine ----------

describe("github on the machine", () => {
  const dataDir = tempDir("gh-test");
  const wiringHome = tempDir("gh-wiring");
  test("the wiring is env only and can be applied twice", () => {
    const home = wiringHome;
    const env: Record<string, string | undefined> = { PATH: "/usr/bin:/bin", GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "a.b", GIT_CONFIG_VALUE_0: "c" };
    const p = installGithubWiring(home, env);
    installGithubWiring(home, env);
    expect(p).toEqual(githubPaths(home));
    expect(env).toEqual({
      PATH: `${p.binDir}:/usr/bin:/bin`,
      CLOUD_TS_GITHUB_SOCK: p.sock,
      GH_CONFIG_DIR: `${home}/.config/gh`,
      GIT_CONFIG_COUNT: "5",
      GIT_CONFIG_KEY_4: "include.path",
      GIT_CONFIG_VALUE_4: p.gitConfig,
      GIT_CONFIG_KEY_0: "a.b",
      GIT_CONFIG_VALUE_0: "c",
      GIT_CONFIG_KEY_1: "credential.https://github.com.helper",
      GIT_CONFIG_VALUE_1: p.helper,
      GIT_CONFIG_KEY_2: "credential.https://github.com.useHttpPath",
      GIT_CONFIG_VALUE_2: "true",
      GIT_CONFIG_KEY_3: "credential.helper",
      GIT_CONFIG_VALUE_3: `${p.helper} --hosts`,
    });
    expect(githubPaths(`/tmp/${"x".repeat(120)}`).sock.length).toBeLessThan(100);
  });

  test("a loopback git proxy in front of GitHub (the machine image's git cache): its credential question goes to the helper first, then to the machine's own", () => {
    const home = tempDir("gh-proxy");
    try {
      const cfg = join(home, "machine.gitconfig");
      const anon = "!f() { echo username=anon; }; f";
      const base = { PATH: process.env.PATH, GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: cfg };
      const set = (...a: string[]) => expect(Bun.spawnSync(["git", "config", "-f", cfg, ...a]).exitCode).toBe(0);
      set("url.http://127.0.0.1:47380/github.com/.insteadOf", "https://github.com/");
      set("--add", "url.http://127.0.0.1:47380/github.com/.insteadOf", "git@github.com:");
      set("url.https://github.com/.pushInsteadOf", "https://github.com/");
      set("url.http://10.0.0.5:80/github.com/.insteadOf", "https://github.com/"); // not this machine: left alone
      set("url.http://127.0.0.1:1/other/.insteadOf", "https://example.test/"); // not GitHub
      set("--add", "credential.http://127.0.0.1:47380.helper", "");
      set("--add", "credential.http://127.0.0.1:47380.helper", anon);
      const env: Record<string, string | undefined> = { ...base };
      const p = installGithubWiring(home, env);
      expect(findGitProxies(home, env)).toEqual([{ origin: "http://127.0.0.1:47380", protocol: "http", host: "127.0.0.1:47380", prefix: "github.com/", helpers: [anon] }]);
      // What git itself reads, with the environment a harness, terminal or exec gets.
      const got = Bun.spawnSync(["git", "config", "--get-all", "credential.http://127.0.0.1:47380.helper"], { env: env as Record<string, string> });
      // git lists the machine's own two lines, then the reset and the two that count.
      expect(got.stdout.toString()).toBe(`\n${anon}\n\n${p.helper}\n${anon}\n`);
      const path = Bun.spawnSync(["git", "config", "--get", "credential.http://127.0.0.1:47380.useHttpPath"], { env: env as Record<string, string> });
      expect(path.stdout.toString().trim()).toBe("true");
      // The proxy went away: nothing is left for it, and a second run changes nothing.
      const before = readFileSync(p.gitConfig, "utf8");
      expect(wireGitProxies(home, env)).toHaveLength(1);
      expect(readFileSync(p.gitConfig, "utf8")).toBe(before);
      set("--unset-all", "url.http://127.0.0.1:47380/github.com/.insteadOf");
      expect(wireGitProxies(home, env)).toEqual([]);
      expect(readFileSync(p.gitConfig, "utf8")).toBe("");
    } finally {
      removeDir(home);
    }
  });

  test("wireGitProxies supports transparent egress (no rewrite) and per-repo Mac proxy coexistence", () => {
    const home = tempDir("gh-transparent-wire");
    try {
      const env: Record<string, string | undefined> = {
        PATH: process.env.PATH,
        GIT_CONFIG_NOSYSTEM: "1",
        GIT_CONFIG_GLOBAL: "/dev/null",
        CLOUD_TS_GITHUB_TRANSPARENT_EGRESS: "1",
      };
      const p = installGithubWiring(home, env);
      // No loopback proxy active -> no blanket https://github.com/ rewrite.
      wireGitProxies(home, env, null, null);
      expect(readFileSync(p.gitConfig, "utf8")).toBe("");

      // Coexistence with a Mac reverse proxy session for alice/mac-repo: rewrites ONLY alice/mac-repo.
      wireGitProxies(home, env, "http://127.0.0.1:43210", ["alice/mac-repo"]);
      const cfg = readFileSync(p.gitConfig, "utf8");
      expect(cfg).toContain('[url "http://127.0.0.1:43210/git/github.com/alice/mac-repo.git"]');
      expect(cfg).toContain('insteadOf = "https://github.com/alice/mac-repo.git"');
      expect(cfg).toContain('[url "http://127.0.0.1:43210/git/github.com/alice/mac-repo"]');
      expect(cfg).toContain('insteadOf = "https://github.com/alice/mac-repo"');
      expect(cfg).not.toContain('insteadOf = "https://github.com/"');
      expect(cfg).not.toContain("acme/app");
    } finally {
      removeDir(home);
    }
  });

  const gh = fakeGithub(Date.now);
  let app: Awaited<ReturnType<typeof start>>;
  let thread: ThreadInfo;

  // The developer's own git and gh setup must not answer: only the cloud-ts helper may.
  const ISOLATE = "unset GH_TOKEN GITHUB_TOKEN GH_REPO; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GH_CONFIG_DIR=/nonexistent;";
  const sh = async (script: string) => {
    const r = await app.control.exec(thread.machineId!, ["/bin/sh", "-c", `${ISOLATE} ${script}`]);
    return { ...r, out: r.stdout.trim() };
  };
  // The control plane's GitHub is the fake's (WEB), which it passes to its machines.
  const fill = (repo: string, pre = "") => sh(`${pre} printf 'protocol=https\\nhost=${new URL(WEB).host}\\npath=${repo}.git\\n\\n' | git credential fill`);
  const password = (stdout: string) => /^password=(.*)$/m.exec(stdout)?.[1];

  beforeAll(async () => {
    app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: gh.fetch })],
      env: { ...process.env, ...ENV },
    });
    const c = (await fetch(`${app.url}/v1/github/connect`, { method: "POST" }).then((r) => r.json())) as { state: string };
    const cb = await fetch(`${app.url}/v1/github/callback?installation_id=101&setup_action=install&state=${c.state}&code=good-code`, { headers: { accept: "application/json" } });
    expect(cb.status).toBe(200);
    // Thread for elsewhere/mine with Mac reverse proxy metadata (ZERO tokens sent!).
    const body: CreateThreadRequest & GithubThreadOptions = {
      agent: "echo",
      prompt: "Reply with exactly: ok",
      repo: { owner: "elsewhere", name: "mine" },
      github: { proxy: { proxy: true, user: "octocat", host: "github.com" } },
    };
    const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify(body) }).then((x) => x.json())) as { thread: ThreadInfo };
    const end = Date.now() + 20_000;
    while (app.control.getThread(r.thread.id)!.marks.turn_end === undefined) {
      if (Date.now() > end) throw new Error("the thread did not start");
      await Bun.sleep(5);
    }
    thread = app.control.getThread(r.thread.id)!;
  }, 30_000);
  afterAll(() => {
    app?.stop();
    removeDir(dataDir, wiringHome);
  });

  test("the git identity is written where the machine has none, follows the person's computer, and never replaces one set on the machine", () => {
    const home = tempDir("gh-ident");
    try {
      const get = (k: string) => Bun.spawnSync(["git", "config", "--file", join(home, ".gitconfig"), "--get", k]).stdout.toString().trim();
      const set = (k: string, v: string) => Bun.spawnSync(["git", "config", "--file", join(home, ".gitconfig"), k, v]);
      expect(applyGitIdentity(home, { name: "Ada Lovelace", email: "ada@example.test" })).toEqual(["name", "email"]);
      expect([get("user.name"), get("user.email")]).toEqual(["Ada Lovelace", "ada@example.test"]);
      // The same again writes nothing.
      expect(applyGitIdentity(home, { name: "Ada Lovelace", email: "ada@example.test" })).toEqual([]);
      // Changed on the person's computer: what this wrote is replaced.
      expect(applyGitIdentity(home, { name: "Ada Lovelace", email: "ada@new.test" })).toEqual(["email"]);
      expect(get("user.email")).toBe("ada@new.test");
      // Set on the machine by the person: left alone, field by field.
      set("user.name", "Machine Me");
      expect(applyGitIdentity(home, { name: "Ada L.", email: "ada@newer.test" })).toEqual(["email"]);
      expect([get("user.name"), get("user.email")]).toEqual(["Machine Me", "ada@newer.test"]);
      // Nothing else of a git config is written.
      expect(readFileSync(join(home, ".gitconfig"), "utf8")).not.toMatch(/signingkey|gpgsign|credential/i);
      expect(applyGitIdentity(home, undefined)).toEqual([]);
    } finally {
      removeDir(home);
    }
  });

  test("no raw token is in any database row or chat event, and /v1/github/device returns 404", async () => {
    const dump = JSON.stringify([app.sql.all("SELECT * FROM threads"), app.sql.all("SELECT * FROM events"), app.sql.all("SELECT * FROM github_installations")]);
    expect(dump).not.toContain("ghp_");
    expect(dump).not.toContain("ghs_");
    expect(dump).toContain("acme");
    expect((await fetch(`${app.url}/v1/github/device`, { method: "POST", body: "{}" })).status).toBe(404);
  });

  test("the machine agent serves the helper and reports its wiring with zero cached tokens", async () => {
    const s = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
    expect(s.installed).toBe(true);
    expect(s.cached).toBe(0);
    expect(s.proxyUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);
    expect((await sh('echo "$PATH"')).out.startsWith(`${s.binDir}:`)).toBe(true);
    expect((await sh(`git config --get-all credential.${WEB}.helper`)).out).toBe(`${s.binDir}/git-credential-cloud-ts`);
  });

  test("git credential helper NEVER pulls raw GitHub tokens into the VM", async () => {
    const before = gh.count("POST /app/installations/101/access_tokens");
    const appFill = await fill("acme/lib");
    expect(password(appFill.stdout)).toBeUndefined();
    const sessionFill = await fill("elsewhere/mine", `export CLOUD_TS_GITHUB_SESSION=${thread.sessionId};`);
    expect(password(sessionFill.stdout)).toBeUndefined();
    expect(gh.count("POST /app/installations/101/access_tokens")).toBe(before);
  });

  test("gh wrapper NEVER injects a raw token; routes Mac proxy sessions through loopback and respects user-set GH_TOKEN", async () => {
    const fake = `${dataDir}/fakebin`;
    const setup = `mkdir -p ${fake} && printf '#!/bin/sh\\necho "token=$GH_TOKEN api=$GITHUB_API_URL args=$*"\\n' > ${fake}/gh && chmod +x ${fake}/gh && export PATH="$(dirname "$(command -v git-credential-cloud-ts)"):${fake}:/usr/bin:/bin";`;
    const s = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
    // Inside Mac proxy session for elsewhere/mine -> routes via loopback proxy with GH_TOKEN unset!
    expect((await sh(`${setup} export CLOUD_TS_GITHUB_SESSION=${thread.sessionId}; gh api repos/elsewhere/mine/pulls -R elsewhere/mine`)).out).toBe(
      `token= api=${s.proxyUrl}/api args=api ${s.proxyUrl}/api/repos/elsewhere/mine/pulls -R elsewhere/mine`,
    );
    // Outside proxy session -> NEVER injects a raw token!
    expect((await sh(`${setup} gh pr list -R acme/lib`)).out).toBe("token= api= args=pr list -R acme/lib");
    expect((await sh(`${setup} gh --version`)).out).toBe("token= api= args=--version");
    expect((await sh(`${setup} GH_TOKEN=mine gh pr list -R acme/lib`)).out).toBe("token=mine api= args=pr list -R acme/lib");
  });

  test("forgetting the login clears Mac proxy state on the machine", async () => {
    const r = (await fetch(`${app.url}/v1/github/threads/${thread.id}/login`, { method: "DELETE" }).then((x) => x.json())) as GithubThreadStatus;
    expect(r).toEqual({ githubLogin: "not_carried", githubUser: null, repo: "elsewhere/mine", source: null, needs: "no_access" });
    const s = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
    expect(s.proxyUrl).toBeNull();
    expect(s.accounts).toEqual([]);
  });
});

// ---------- PlatformEdge zero-token clone/push, git identity, and snapshots on a local machine ----------

describe("zero-token git via PlatformEdge, git identity, and snapshots on the machine", () => {
  const dataDir = tempDir("gh-acc");
  const hostRoot = tempDir("gh-host");
  const gh = fakeGithub(Date.now);
  const host = fakeGitHost(hostRoot, (repo, password) => (repo === "acme/app" || repo === "acme/lib") && password === "edge-app-injected");
  let edgeServer: ReturnType<typeof Bun.serve>;
  let app: Awaited<ReturnType<typeof start>>;
  let thread: ThreadInfo;
  let home: string;
  const sh = async (script: string, cwd = "") => {
    const pre = "unset GH_TOKEN GITHUB_TOKEN GH_REPO; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0;";
    const r = await app.control.exec(thread.machineId!, ["/bin/sh", "-c", `${pre} ${cwd ? `cd "${cwd}" &&` : ""} ${script}`]);
    return { ...r, out: r.stdout.trim() };
  };
  const ghConfig = () => join(home, ".config", "gh");

  beforeAll(async () => {
    for (const name of ["app", "lib"]) {
      const src = makeRepo(join(hostRoot, "src"), "acme", name);
      git(hostRoot, "clone", "-q", "--bare", src.dir, join(hostRoot, "acme", `${name}.git`));
    }
    edgeServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(req) {
        const u = new URL(req.url);
        if (u.pathname.startsWith("/v1/cloud/github/git/")) {
          const rest = u.pathname.slice("/v1/cloud/github/git".length);
          const body = req.method !== "GET" && req.method !== "HEAD" ? await req.arrayBuffer() : undefined;
          const headers = new Headers(req.headers);
          headers.set("authorization", `Basic ${Buffer.from("x-access-token:edge-app-injected").toString("base64")}`);
          return fetch(`${host.url}${rest}${u.search}`, { method: req.method, headers, body });
        }
        return new Response("not found", { status: 404 });
      },
    });
    app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: gh.fetch }), machinesLifecycleFeature, repos],
      env: {
        ...process.env,
        ...ENV,
        CLOUD_TS_GITHUB_WEB_URL: "https://github.com",
        CLOUD_TS_GITHUB_EDGE_URL: `http://127.0.0.1:${edgeServer.port}/v1/cloud/github`,
      },
    });
    const c = (await fetch(`${app.url}/v1/github/connect`, { method: "POST" }).then((r) => r.json())) as { state: string };
    await fetch(`${app.url}/v1/github/callback?installation_id=101&setup_action=install&state=${c.state}&code=good-code`, { headers: { accept: "application/json" } });
    const body: CreateThreadRequest & GithubThreadOptions = {
      agent: "echo",
      prompt: "Reply with exactly: ok",
      repo: { owner: "acme", name: "app", ref: "main" },
      github: { identity: { name: "Ada Lovelace", email: "ada@example.test" } },
    };
    const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify(body) }).then((x) => x.json())) as { thread: ThreadInfo };
    const end = Date.now() + 30_000;
    while (app.control.getThread(r.thread.id)!.marks.turn_end === undefined) {
      if (Date.now() > end) throw new Error("the thread did not start");
      await Bun.sleep(5);
    }
    thread = app.control.getThread(r.thread.id)!;
    home = (await sh('echo "$CLOUD_TS_HOME"')).out;
  }, 60_000);
  afterAll(() => {
    app?.stop();
    edgeServer?.stop(true);
    host.stop();
    removeDir(dataDir, hostRoot);
  }, 60_000);

  test("the private repo is cloned at the start via PlatformEdge with ZERO tokens in the VM or checkout", async () => {
    const dir = join(home, "repos", "acme", "app");
    expect((await sh("git rev-parse --abbrev-ref HEAD", dir)).out).toBe("main");
    expect((await sh("git config --get remote.origin.url", dir)).out).toBe("https://github.com/acme/app.git");
    expect(readFileSync(join(dir, ".git", "config"), "utf8")).not.toContain("edge-app-injected");
    expect(host.seen.find((x) => x.repo === "acme/app")?.password).toBe("edge-app-injected");
  }, 60_000);

  test("the person's git identity is the machine user's, before the first turn ended", async () => {
    const cfg = readFileSync(join(home, ".gitconfig"), "utf8");
    expect(cfg).toContain("name = Ada Lovelace");
    expect(cfg).toContain("email = ada@example.test");
    // A commit made there is theirs, with no identity passed.
    const r = await app.control.exec(thread.machineId!, ["/bin/sh", "-c", `unset GIT_CONFIG_GLOBAL; export HOME="${home}" GIT_CONFIG_NOSYSTEM=1; cd "${join(home, "repos", "acme", "app")}" && git commit -q --allow-empty -m who && git log -1 --format='%an <%ae>'`]);
    expect(r.stdout.trim()).toBe("Ada Lovelace <ada@example.test>");
  }, 60_000);

  test("no raw personal OAuth tokens are ever written to ~/.config/gh/hosts.yml on the VM", async () => {
    const s = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
    expect(s.ghConfigDir).toBe(ghConfig());
    expect((await sh('echo "$GH_CONFIG_DIR"')).out).toBe(ghConfig());
    expect(existsSync(join(ghConfig(), "hosts.yml"))).toBe(false);
  }, 60_000);

  test("git push and ls-remote flow through PlatformEdge with ZERO tokens in the VM", async () => {
    const dir = join(home, "repos", "acme", "app");
    const before = host.seen.length;
    const push = await sh("git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m work && git push -q origin HEAD:refs/heads/feature 2>&1", dir);
    expect(push.code).toBe(0);
    expect(host.seen.slice(before).filter((x) => x.service === "git-receive-pack").map((x) => x.password)[0]).toBe("edge-app-injected");
    expect(git(hostRoot, "--git-dir", join(hostRoot, "acme", "app.git"), "rev-parse", "--verify", "refs/heads/feature")).toMatch(/^[0-9a-f]{40}$/);
    const ls = await sh("git ls-remote https://github.com/acme/lib.git", "/tmp");
    expect(ls.code).toBe(0);
    expect(host.seen.at(-1)).toMatchObject({ repo: "acme/lib", password: "edge-app-injected" });
  }, 60_000);

  test("a snapshot holds no token and seals proxy state", async () => {
    const r = await fetch(`${app.url}/v1/machines/${thread.machineId}/snapshot`, { method: "POST", body: "{}" });
    expect(r.status).toBe(200);
    const { snapshotId } = (await r.json()) as { snapshotId: string };
    const snap = join(dataDir, "machines", "_snapshots", snapshotId);
    expect(existsSync(snap)).toBe(true);
    const files = (dir: string): string[] => readdirSync(dir, { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? files(join(dir, e.name)) : e.isFile() ? [join(dir, e.name)] : []));
    for (const f of files(snap)) {
      const content = readFileSync(f, "latin1");
      expect(content.includes("ghp_")).toBe(false);
      expect(content.includes("ghs_")).toBe(false);
    }
    expect(existsSync(join(ghConfig(), "hosts.yml"))).toBe(false);
  }, 60_000);

  test("a clone that fails ends the start with the start card's code, git's words and a retry", async () => {
    const body: CreateThreadRequest = { agent: "echo", prompt: "Reply with exactly: ok", repo: { owner: "acme", name: "gone" } };
    const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify(body) }).then((x) => x.json())) as { thread: ThreadInfo };
    const end = Date.now() + 30_000;
    while (app.control.getThread(r.thread.id)!.status !== "error") {
      if (Date.now() > end) throw new Error("the start did not end");
      await Bun.sleep(5);
    }
    const err = app.control.events(r.thread.id).map((e) => e.ev).find((e) => e.t === "error");
    expect(err).toMatchObject({ code: "cloud_start_failed", details: { retryable: true, reason: "repo_clone_failed", repo: "acme/gone" } });
    expect((err as { message: string }).message).toStartWith("github.com/acme/gone ");
    expect((err as { message: string }).message).toContain("clone failed:");
    await app.control.deleteMachine(app.control.getThread(r.thread.id)!.machineId!);
    const errors = app.control.events(r.thread.id).map((e) => e.ev).filter((e) => e.t === "error");
    expect(errors).toHaveLength(1);
    expect(errors[0]).toMatchObject({ code: "cloud_start_failed" });
  }, 60_000);
});

describe("the bridge's gh accounts", () => {
  test("ONLY the single active (or pinned) github.com account is inspected; never scrapes GHE or inactive accounts", async () => {
    const { ghAccounts, activeToken } = await import("../apps/cmux-bridge/src/github.ts");
    const dir = tempDir("gh-bridge");
    const fake = join(dir, "gh");
    const status = JSON.stringify({
      hosts: {
        "github.com": [
          { state: "success", active: true, host: "github.com", login: "octocat" },
          { state: "error", active: false, host: "github.com", login: "alt" },
        ],
        "ghe.example.test": [{ state: "success", active: true, host: "ghe.example.test", login: "carol" }],
      },
    });
    await Bun.write(
      fake,
      `#!/bin/sh
[ -n "$GH_TOKEN" ] && { echo "leaked" ; exit 1; }
if [ "$1 $2 $3" = "auth status --json" ]; then [ -f "${dir}/old" ] && exit 1; echo '${status}'; exit 0; fi
if [ "$1 $2" = "auth token" ]; then
  case "$4 $6" in
    "github.com octocat"|"github.com ") echo ghp_person ;;
    "github.com alt") echo ghp_alt ;;
    "ghe.example.test carol") echo ghp_carol ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exit 1
`,
    );
    Bun.spawnSync(["chmod", "+x", fake]);
    const env = { PATH: process.env.PATH, CMUX_CLOUD_V2_GH: fake, GH_TOKEN: "from-an-agent" };
    Bun.spawnSync([fake, "--version"], { timeout: 60_000 });
    // Default: ONLY the single active github.com account (never GHE, never inactive accounts).
    const all = ghAccounts(env)!;
    expect(all).toEqual([{ host: "github.com", user: "octocat", token: "ghp_person", active: true }]);
    expect(activeToken(all)).toBe("ghp_person");
    // Pinned account (`CMUX_CLOUD_V2_GITHUB_ACCOUNT` / `cloud.githubLoginAccount`): selects ONLY that github.com account.
    expect(ghAccounts({ ...env, CMUX_CLOUD_V2_GITHUB_ACCOUNT: "alt" })).toEqual([
      { host: "github.com", user: "alt", token: "ghp_alt", active: true },
    ]);
    await Bun.write(join(dir, "old"), "");
    expect(ghAccounts(env)).toEqual([{ host: "github.com", user: "", token: "ghp_person", active: true }]);
    removeDir(dir);
  }, 90_000);

  test("the repository picker: active github.com account only, search by words and by name", async () => {
    const { githubPicker } = await import("../apps/cmux-bridge/src/github.ts");
    const dir = tempDir("gh-picker");
    const fake = join(dir, "gh");
    const status = JSON.stringify({
      hosts: {
        "github.com": [
          { active: false, host: "github.com", login: "alt" },
          { active: true, host: "github.com", login: "octocat" },
        ],
        "ghe.example.test": [{ active: true, host: "ghe.example.test", login: "carol" }],
      },
    });
    const page = (owner: string, from: number, count: number) =>
      JSON.stringify(Array.from({ length: count }, (_, i) => ({ full_name: `${owner}/r${from + i}`, private: (from + i) % 2 === 0, default_branch: "main" })));
    await Bun.write(
      fake,
      `#!/bin/sh
if [ "$1 $2 $3" = "auth status --json" ]; then [ -f "${dir}/none" ] && exit 1; echo '${status}'; exit 0; fi
if [ "$1 $2" = "auth token" ]; then
  [ -n "$GH_TOKEN" ] && { echo leaked; exit 1; }
  [ -f "${dir}/none" ] && exit 1
  case "$4 $6" in "github.com octocat") echo ghp_person ;; "github.com alt") echo ghp_alt ;; "ghe.example.test carol") echo ghp_carol ;; *) exit 1 ;; esac
  exit 0
fi
if [ "$1" = "api" ]; then
  echo "$GH_TOKEN $4" >> "${dir}/calls"
  case "$GH_TOKEN $4" in
    "ghp_person user/repos?per_page=100&sort=pushed&page=1") cat "${dir}/p1" ;;
    "ghp_person user/repos?per_page=100&sort=pushed&page=2") cat "${dir}/p2" ;;
    "ghp_person user/repos?per_page=100&sort=pushed&page=3") cat "${dir}/p3" ;;
    "ghp_person user/repos?per_page=100&sort=pushed&page=4") cat "${dir}/p4" ;;
    "ghp_person repos/acme/deep") echo '{"full_name":"acme/deep","private":true,"default_branch":"main"}' ;;
    *) echo "gh: unexpected $4" >&2; exit 1 ;;
  esac
  exit 0
fi
exit 1
`,
    );
    await Bun.write(join(dir, "p1"), page("octocat", 0, 100));
    await Bun.write(join(dir, "p2"), page("octocat", 100, 100));
    await Bun.write(join(dir, "p3"), page("octocat", 200, 100));
    await Bun.write(join(dir, "p4"), page("octocat", 300, 7));
    Bun.spawnSync(["chmod", "+x", fake]);
    Bun.spawnSync([fake, "--version"], { timeout: 60_000 });
    const env = { PATH: process.env.PATH, CMUX_CLOUD_V2_GH: fake, GH_TOKEN: "from-an-agent", CMUX_CLOUD_V2_GITHUB_LOGIN: "on" };

    const partials: number[] = [];
    const open = await githubPicker(env, null, undefined, false, false, {
      onPartial: (p) => partials.push(p.repos.length),
    });
    // First page is announced immediately while remaining pages load in parallel.
    expect(partials).toEqual([100]);
    // ONLY the active github.com account, no GHE, no inactive accounts, and no token in the answer.
    expect(open.accounts).toEqual([{ host: "github.com", user: "octocat", active: true }]);
    expect(JSON.stringify(open)).not.toContain("ghp_");
    expect(open.carried).toBe(true);
    expect(open.repos.length).toBe(300);
    expect(open.repos[0]).toEqual({ full_name: "octocat/r0", private: true, default_branch: "main" });
    expect(open.truncated).toBe(true);
    expect(open.error).toBeUndefined();

    const kept = join(dir, "picker.json");
    await githubPicker(env, null, kept);
    expect(statSync(kept).mode & 0o777).toBe(0o600);
    await Bun.write(join(dir, "calls"), "");
    const again = await githubPicker(env, null, kept);
    expect(again.repos.length).toBe(300);
    expect(readFileSync(join(dir, "calls"), "utf8")).toBe("");
    const held = await githubPicker(env, null, kept, true);
    expect([held.repos.length, held.pending]).toEqual([300, undefined]);
    expect(await githubPicker(env, null, join(dir, "none.json"), true)).toMatchObject({ repos: [], pending: true });
    const old = join(dir, "old.json");
    await Bun.write(old, JSON.stringify({ ...JSON.parse(readFileSync(kept, "utf8")), at: Date.now() - 3600_000 }));
    const stale = await githubPicker(env, null, old, true);
    expect([stale.repos.length, stale.pending]).toEqual([300, true]);
    expect(readFileSync(join(dir, "calls"), "utf8")).toBe("");
    const near = await githubPicker(env, "octocat r29", kept);
    expect(near.repos.map((r) => r.full_name)).toEqual(["octocat/r29", "octocat/r290", "octocat/r291", "octocat/r292", "octocat/r293", "octocat/r294", "octocat/r295", "octocat/r296", "octocat/r297", "octocat/r298", "octocat/r299"]);
    expect(near.truncated).toBe(true);
    expect(readFileSync(join(dir, "calls"), "utf8")).toBe("");
    const far = await githubPicker(env, "octocat r306", kept);
    expect(far.repos.map((r) => r.full_name)).toEqual(["octocat/r306"]);
    expect(far.truncated).toBe(false);
    expect(readFileSync(join(dir, "calls"), "utf8")).toBe("ghp_person user/repos?per_page=100&sort=pushed&page=4\n");
    const named = await githubPicker(env, "acme/deep");
    expect(named.repos).toEqual([{ full_name: "acme/deep", private: true, default_branch: "main" }]);
    expect(named.truncated).toBe(false);

    await Bun.write(join(dir, "none"), "");
    await Bun.write(join(dir, "calls"), "");
    expect(await githubPicker(env)).toEqual({ accounts: [], carried: true, repos: [], truncated: false, query: null });
    expect(readFileSync(join(dir, "calls"), "utf8")).toBe("");
    removeDir(dir);
  }, 90_000);
});

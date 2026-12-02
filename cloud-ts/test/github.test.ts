import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { createVerify, generateKeyPairSync } from "node:crypto";
import { rmSync } from "node:fs";
import type { CreateThreadRequest, MachineInfo, ThreadInfo, ToMachine } from "@cloud-ts/protocol";
import { githubPaths, installGithubWiring } from "../apps/machine/src/ext/github.ts";
import {
  GITHUB_NS,
  type GithubMachineStatus,
  type GithubReposResponse,
  type GithubStatus,
  type GithubThreadOptions,
  type GithubThreadStatus,
  parseRepoPath,
} from "../packages/protocol/src/ext/github.ts";
import { GithubError, githubFeature, pkcs8FromPem } from "../server/control/src/features/github.ts";
import type { FeatureCtx, RouteHandler, RouteRequest } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { BunSql } from "../server/control/src/sql.ts";

// ---------- a fake GitHub: no test here touches the network ----------

const API = "https://api.github.test";
const WEB = "https://github.test";
const MIN = 60_000;

// GitHub hands out PKCS#1 keys, so the fake App has one too.
const keys = generateKeyPairSync("rsa", { modulusLength: 2048 });
const PKCS1_PEM = keys.privateKey.export({ type: "pkcs1", format: "pem" }) as string;

type FakeInstallation = { account: string; type: "User" | "Organization"; repos: string[]; selection?: "all" | "selected" };

function fakeGithub(clock: () => number) {
  const installations = new Map<number, FakeInstallation>([
    [101, { account: "acme", type: "Organization", repos: ["app", "lib", "short", ...Array.from({ length: 120 }, (_, i) => `svc-${i}`)], selection: "all" }],
    [202, { account: "octocat", type: "User", repos: ["dotfiles"] }],
  ]);
  // The person's own tokens, and what each can do.
  const people = new Map<string, { login: string; repos: Record<string, "push" | "pull"> }>([
    ["ghp_person", { login: "octocat", repos: { "acme/app": "push", "acme/lib": "pull", "elsewhere/readonly": "pull", "elsewhere/mine": "push" } }],
    ["ghu_person", { login: "octocat", repos: {} }],
  ]);
  const minted = new Map<string, { installation: number; repos: string[] | null }>();
  const calls: string[] = [];
  let n = 0;

  const appAuth = (h: Headers) => {
    const [head, payload, sig] = (h.get("authorization") ?? "").replace("Bearer ", "").split(".");
    if (!head || !payload || !sig) return false;
    const ok = createVerify("RSA-SHA256").update(`${head}.${payload}`).verify(keys.publicKey, Buffer.from(sig, "base64url"));
    const p = JSON.parse(Buffer.from(payload, "base64url").toString()) as { iss: string; exp: number; iat: number };
    return ok && p.iss === "4242" && p.exp * 1000 > clock() && p.exp - p.iat <= 600;
  };
  const j = (body: unknown, status = 200) => Response.json(body, { status });

  async function fetchFake(input: string, init?: RequestInit): Promise<Response> {
    const url = new URL(input);
    const method = init?.method ?? "GET";
    const h = new Headers(init?.headers);
    const bearer = (h.get("authorization") ?? "").replace("Bearer ", "");
    const body = init?.body ? (JSON.parse(init.body as string) as Record<string, unknown>) : {};
    calls.push(`${method} ${url.pathname}`);
    if (url.origin === WEB && url.pathname === "/login/oauth/access_token") {
      return body.client_id === "Iv1.client" && body.client_secret === "shh" && body.code === "good-code" ? j({ access_token: "ghu_person" }) : j({ error: "bad_verification_code" });
    }
    if (url.origin !== API) throw new Error(`unexpected network call to ${input}`);
    let m: RegExpExecArray | null;
    if (url.pathname === "/app") return appAuth(h) ? j({ slug: "cmux-cloud-test" }) : j({}, 401);
    if ((m = /^\/app\/installations\/(\d+)$/.exec(url.pathname))) {
      if (!appAuth(h)) return j({}, 401);
      const i = installations.get(Number(m[1]));
      return i ? j({ id: Number(m[1]), account: { login: i.account, type: i.type }, repository_selection: i.selection ?? "selected", suspended_at: null }) : j({}, 404);
    }
    if ((m = /^\/app\/installations\/(\d+)\/access_tokens$/.exec(url.pathname)) && method === "POST") {
      if (!appAuth(h)) return j({}, 401);
      const id = Number(m[1]);
      const i = installations.get(id);
      if (!i) return j({ message: "Not Found" }, 404);
      const repos = (body.repositories as string[] | undefined) ?? null;
      if (repos?.some((r) => !i.repos.includes(r))) return j({ message: "There is at least one repository that does not exist or is not accessible" }, 422);
      const token = `ghs_${id}_${repos?.join("+") ?? "all"}_${++n}`;
      minted.set(token, { installation: id, repos });
      const life = repos?.[0] === "short" ? 5 * MIN : 60 * MIN;
      return j({ token, expires_at: new Date(clock() + life).toISOString() }, 201);
    }
    if (url.pathname === "/installation/repositories") {
      const t = minted.get(bearer);
      if (!t) return j({}, 401);
      const i = installations.get(t.installation)!;
      const page = Number(url.searchParams.get("page") ?? 1);
      const slice = i.repos.slice((page - 1) * 100, page * 100);
      return j({
        total_count: i.repos.length,
        repositories: slice.map((name) => ({ name, full_name: `${i.account}/${name}`, private: true, default_branch: "main", owner: { login: i.account }, permissions: { push: true } })),
      });
    }
    if (url.pathname === "/user") {
      const p = people.get(bearer);
      return p ? j({ login: p.login }) : j({ message: "Bad credentials" }, 401);
    }
    if (url.pathname === "/user/installations") return bearer === "ghu_person" ? j({ installations: [{ id: 101 }] }) : j({}, 401);
    if ((m = /^\/repos\/([^/]+\/[^/]+)$/.exec(url.pathname))) {
      const p = people.get(bearer);
      if (!p) return j({}, 401);
      const access = p.repos[m[1]!];
      return access ? j({ full_name: m[1], permissions: { pull: true, push: access === "push" } }) : j({}, 404);
    }
    return j({ message: `fake GitHub has no ${method} ${url.pathname}` }, 404);
  }
  return { fetch: fetchFake, installations, calls, count: (c: string) => calls.filter((x) => x === c).length };
}

const ENV = {
  CLOUD_TS_GITHUB_APP_ID: "4242",
  CLOUD_TS_GITHUB_APP_PRIVATE_KEY: PKCS1_PEM.replace(/\n/g, "\\n"), // as it sits in an env file
  CLOUD_TS_GITHUB_API_URL: API,
  CLOUD_TS_GITHUB_WEB_URL: WEB,
};

// ---------- the feature alone, on an in-memory database ----------

function harness(env: Record<string, string | undefined> = ENV) {
  let nowMs = Date.parse("2026-12-01T00:00:00Z");
  const gh = fakeGithub(() => nowMs);
  const feature = githubFeature({ fetch: gh.fetch, now: () => nowMs });
  const threads = new Map<string, ThreadInfo>();
  const machines = new Map<string, MachineInfo>();
  const sent: { machineId: string; m: ToMachine }[] = [];
  const ctx = {
    sql: new BunSql(":memory:"),
    env,
    control: {
      getThread: (id: string) => threads.get(id),
      listThreads: () => [...threads.values()],
      getMachine: (id: string) => machines.get(id),
    },
    sendToMachine: (machineId: string, m: ToMachine) => (sent.push({ machineId, m }), true),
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
    return call<{ ok?: boolean; error?: string }>("GET /v1/github/callback", {
      url: `http://cloud.test/v1/github/callback?installation_id=${installationId}&setup_action=install&state=${c.body.state}`,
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
  return { gh, feature, ctx, call, connect, thread, sent, advance: (ms: number) => (nowMs += ms), now: () => nowMs };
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

  test("without App credentials it says so and mints nothing", async () => {
    const h = harness({});
    const s = await h.call<GithubStatus>("GET /v1/github/status");
    expect(s.body).toEqual({ configured: false, connected: false, appSlug: null, installations: [] });
    expect((await h.call("POST /v1/github/connect")).status).toBe(503);
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/app" })).rejects.toMatchObject({ code: "not_configured" });
    expect(h.gh.calls).toEqual([]);
  });

  test("connect: the callback stores the installation for the team that asked, once", async () => {
    const h = harness();
    const c = await h.call<{ state: string }>("POST /v1/github/connect", { body: { returnTo: "/app/settings" } });
    const cb = `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${c.body.state}`;
    expect((await h.call("GET /v1/github/callback", { url: cb.replace(c.body.state, "ghs_forged") })).status).toBe(400);
    expect((await h.call("GET /v1/github/callback", { url: cb.replace("101", "999") })).status).toBe(400); // not this App's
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

  test("the person's own login: first when it can push, behind the App when it can only read", async () => {
    const h = harness();
    await h.connect(101);
    const t = h.thread("a", { repo: { owner: "acme", name: "app" } });
    expect(await h.feature.setLogin(t.sessionId, "ghp_person")).toEqual({ user: "octocat", rejected: false });
    const cred = (repo: string) => h.feature.credentialFor({ teamId: "t1", repo, sessionId: t.sessionId });
    expect(await cred("acme/app")).toEqual({ token: "ghp_person", expiresAt: null, source: "login", user: "octocat", repo: "acme/app" });
    expect(await cred("acme/lib")).toMatchObject({ source: "app" }); // read-only login, the App covers it
    expect(await cred("elsewhere/readonly")).toMatchObject({ source: "login" }); // read-only login, no App
    expect(await cred("elsewhere/mine")).toMatchObject({ source: "login" });
    await expect(cred("elsewhere/secret")).rejects.toMatchObject({ code: "no_access" });
    // Another session never gets it.
    expect(await h.feature.credentialFor({ teamId: "t1", repo: "acme/app", sessionId: "s_other" })).toMatchObject({ source: "app" });

    const st = await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "a" } });
    expect(st.body).toEqual({ githubLogin: "carried", githubUser: "octocat", repo: "acme/app", source: "login", needs: null });
    const gone = await h.call<GithubThreadStatus>("DELETE /v1/github/threads/:id/login", { params: { id: "a" } });
    expect(gone.body).toEqual({ githubLogin: "not_carried", githubUser: null, repo: "acme/app", source: "app", needs: null });
    expect(h.sent.at(-1)).toEqual({ machineId: "m1", m: { op: "ext", ns: GITHUB_NS, type: "forget", body: { sessionId: t.sessionId } } });
    expect((await h.call("GET /v1/github/threads/:id", { params: { id: "a" }, team: "t2" })).status).toBe(404);
  });

  test("a login GitHub refuses is dropped, and the thread says what it needs", async () => {
    const h = harness();
    const t = h.thread("b", { repo: { owner: "acme", name: "app" } });
    const put = await h.call<GithubThreadStatus>("PUT /v1/github/threads/:id/login", { params: { id: "b" }, body: { token: "ghp_revoked" } });
    expect(put.body).toEqual({ githubLogin: "not_carried", githubUser: null, loginRejected: true, repo: "acme/app", source: null, needs: "not_connected" });
    const ok = await h.call<GithubThreadStatus>("PUT /v1/github/threads/:id/login", { params: { id: "b" }, body: { token: "ghp_person" } });
    expect(ok.body).toMatchObject({ githubLogin: "carried", source: "login", needs: null });
    expect(h.sent.at(-1)!.m).toMatchObject({ type: "forget", body: { sessionId: t.sessionId } });
  });

  test("beforeSessionStart: the env contract, and the token leaves the request", async () => {
    const h = harness();
    await h.connect(101);
    const machine = h.ctx.control.getMachine("m1")!;
    const run = (thread: ThreadInfo, req: CreateThreadRequest & GithubThreadOptions) => h.feature.beforeSessionStart!({ thread, machine, req }, h.ctx);

    // No repo: no env, so the session keeps its warm harness. The login is still carried.
    const plain = h.thread("p");
    const preq = { github: { token: "ghp_person" } };
    expect(await run(plain, preq)).toBeUndefined();
    expect(preq.github).toEqual({} as never);
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "p" } })).body).toMatchObject({ githubLogin: "carried", githubUser: "octocat" });

    const app = h.thread("r", { repo: { owner: "acme", name: "lib" } });
    expect(await run(app, { github: { login: "not_carried" } })).toEqual({
      env: {
        GIT_TOKEN: expect.stringMatching(/^ghs_101_lib_/),
        GIT_TOKEN_USER: "x-access-token",
        GIT_TOKEN_HOST: "github.com",
        GIT_TOKEN_SOURCE: "app",
        GIT_TOKEN_EXPIRES_AT: String(h.now() + 60 * MIN),
        CLOUD_TS_GITHUB_SESSION: app.sessionId,
      },
    });
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: "r" } })).body.githubLogin).toBe("not_carried");

    const own = h.thread("o", { repo: { owner: "elsewhere", name: "mine" } });
    expect(await run(own, { github: { token: "ghp_person" } })).toEqual({
      env: { GIT_TOKEN: "ghp_person", GIT_TOKEN_USER: "x-access-token", GIT_TOKEN_HOST: "github.com", GIT_TOKEN_SOURCE: "login", CLOUD_TS_GITHUB_SESSION: own.sessionId },
    });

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

  test("a machine's token request is answered for its own sessions only", async () => {
    const h = harness();
    await h.connect(101);
    const t = h.thread("a", { repo: { owner: "acme", name: "app" } });
    const elsewhere = h.thread("x", { machineId: "m2" });
    await h.feature.setLogin(t.sessionId, "ghp_person");
    await h.feature.setLogin(elsewhere.sessionId, "ghp_person");
    const ask = async (body: object) => {
      h.feature.onMachineExt!("m1", { op: "ext", ns: GITHUB_NS, type: "token", id: "q1", body }, h.ctx);
      for (let i = 0; i < 200 && h.sent.at(-1)?.m.op !== "ext"; i++) await Bun.sleep(1);
      const m = h.sent.pop()!.m as Extract<ToMachine, { op: "ext" }>;
      expect(m).toMatchObject({ ns: GITHUB_NS, type: "token.result", id: "q1" });
      return m.body as Record<string, unknown>;
    };
    expect(await ask({ repo: "acme/lib" })).toMatchObject({ source: "app", repo: "acme/lib" });
    expect(await ask({ sessionId: t.sessionId })).toMatchObject({ source: "login", repo: "acme/app" }); // the session's own repo
    expect(await ask({ sessionId: elsewhere.sessionId, repo: "elsewhere/mine" })).toMatchObject({ code: "no_access" }); // not this machine's session
    expect(await ask({})).toMatchObject({ code: "no_repo" });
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
  test("the wiring is env only and can be applied twice", () => {
    const home = `/tmp/cloud-ts-gh-wiring-${process.pid}`;
    const env: Record<string, string | undefined> = { PATH: "/usr/bin:/bin", GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "a.b", GIT_CONFIG_VALUE_0: "c" };
    const p = installGithubWiring(home, env);
    installGithubWiring(home, env);
    expect(p).toEqual(githubPaths(home));
    expect(env).toEqual({
      PATH: `${p.binDir}:/usr/bin:/bin`,
      CLOUD_TS_GITHUB_SOCK: p.sock,
      GIT_CONFIG_COUNT: "3",
      GIT_CONFIG_KEY_0: "a.b",
      GIT_CONFIG_VALUE_0: "c",
      GIT_CONFIG_KEY_1: "credential.https://github.com.helper",
      GIT_CONFIG_VALUE_1: p.helper,
      GIT_CONFIG_KEY_2: "credential.https://github.com.useHttpPath",
      GIT_CONFIG_VALUE_2: "true",
    });
    expect(githubPaths(`/tmp/${"x".repeat(120)}`).sock.length).toBeLessThan(100);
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
  const fill = (repo: string, pre = "") => sh(`${pre} printf 'protocol=https\\nhost=github.com\\npath=${repo}.git\\n\\n' | git credential fill`);
  const password = (stdout: string) => /^password=(.*)$/m.exec(stdout)?.[1];

  beforeAll(async () => {
    app = await start({
      port: 0,
      dataDir: `/tmp/cloud-ts-gh-test-${process.pid}`,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: gh.fetch })],
      env: { ...process.env, ...ENV },
    });
    const c = (await fetch(`${app.url}/v1/github/connect`, { method: "POST" }).then((r) => r.json())) as { state: string };
    const cb = await fetch(`${app.url}/v1/github/callback?installation_id=101&setup_action=install&state=${c.state}`, { headers: { accept: "application/json" } });
    expect(cb.status).toBe(200);
    // "Use my GitHub login": the person's token rides in the start request.
    const body: CreateThreadRequest & GithubThreadOptions = { agent: "echo", prompt: "Reply with exactly: ok", repo: { owner: "acme", name: "app" }, github: { token: "ghp_person" } };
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
    rmSync(`/tmp/cloud-ts-gh-test-${process.pid}`, { recursive: true, force: true });
    rmSync(`/tmp/cloud-ts-gh-wiring-${process.pid}`, { recursive: true, force: true });
  });

  test("the person's token is in no database row and no chat event", () => {
    const dump = JSON.stringify([app.sql.all("SELECT * FROM threads"), app.sql.all("SELECT * FROM events"), app.sql.all("SELECT * FROM github_installations")]);
    expect(dump).not.toContain("ghp_person");
    expect(dump).toContain("acme");
  });

  test("the machine agent serves the helper and reports its wiring", async () => {
    const s = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
    expect(s.installed).toBe(true);
    expect((await sh('echo "$PATH"')).out.startsWith(`${s.binDir}:`)).toBe(true);
    expect((await sh("git config --get-all credential.https://github.com.helper")).out).toBe(`${s.binDir}/git-credential-cloud-ts`);
  });

  test("git gets an App token for the repo it asks about, with no session", async () => {
    const a = await fill("acme/lib");
    expect(a.stdout).toContain("username=x-access-token");
    expect(password(a.stdout)).toStartWith("ghs_101_lib_");
    // Asked again: the machine answers from memory.
    const before = gh.count("POST /app/installations/101/access_tokens");
    expect(password((await fill("acme/lib")).stdout)).toBe(password(a.stdout)!);
    expect(gh.count("POST /app/installations/101/access_tokens")).toBe(before);
  });

  test("a token near its expiry is replaced before git uses it", async () => {
    // The fake gives acme/short five minutes of life: under the machine's ten-minute margin.
    const a = password((await fill("acme/short")).stdout);
    const b = password((await fill("acme/short")).stdout);
    expect(a).toStartWith("ghs_101_short_");
    expect(b).toStartWith("ghs_101_short_");
    expect(b).not.toBe(a);
  });

  test("inside the session, git gets the person's own login; outside it does not", async () => {
    const byEnv = await fill("acme/app", `export CLOUD_TS_GITHUB_SESSION=${thread.sessionId};`);
    expect(password(byEnv.stdout)).toBe("ghp_person");
    const byFolder = await fill("acme/app", `cd "$CLOUD_TS_HOME/chats/${thread.sessionId}" &&`);
    expect(password(byFolder.stdout)).toBe("ghp_person");
    expect(password((await fill("acme/app")).stdout)).toStartWith("ghs_101_app_");
  });

  test("git gets nothing, and a reason, for a repo nobody covers", async () => {
    const r = await fill("elsewhere/secret");
    expect(password(r.stdout)).toBeUndefined();
    expect(r.stderr).toContain("cloud-ts: the GitHub App is not installed on elsewhere/secret");
  });

  test("gh runs with a fresh token for the repo, for that process only", async () => {
    const fake = `/tmp/cloud-ts-gh-test-${process.pid}/fakebin`;
    const setup = `mkdir -p ${fake} && printf '#!/bin/sh\\necho "token=$GH_TOKEN args=$*"\\n' > ${fake}/gh && chmod +x ${fake}/gh && export PATH="$(dirname "$(command -v git-credential-cloud-ts)"):${fake}:/usr/bin:/bin";`;
    expect((await sh(`${setup} gh pr list -R acme/lib`)).out).toMatch(/^token=ghs_101_lib_\d+ args=pr list -R acme\/lib$/);
    expect((await sh(`${setup} export CLOUD_TS_GITHUB_SESSION=${thread.sessionId}; gh pr view 1`)).out).toBe("token=ghp_person args=pr view 1");
    expect((await sh(`${setup} gh --version`)).out).toBe("token= args=--version");
    expect((await sh(`${setup} GH_TOKEN=mine gh pr list -R acme/lib`)).out).toBe("token=mine args=pr list -R acme/lib");
    expect((await sh(`${setup} gh pr list -R elsewhere/secret; echo "left=$GH_TOKEN"`)).out).toBe("token= args=pr list -R elsewhere/secret\nleft=");
  });

  test("forgetting the login reaches the machine's memory", async () => {
    const pre = `export CLOUD_TS_GITHUB_SESSION=${thread.sessionId};`;
    expect(password((await fill("acme/app", pre)).stdout)).toBe("ghp_person");
    const r = (await fetch(`${app.url}/v1/github/threads/${thread.id}/login`, { method: "DELETE" }).then((x) => x.json())) as GithubThreadStatus;
    expect(r).toEqual({ githubLogin: "not_carried", githubUser: null, repo: "acme/app", source: "app", needs: null });
    expect(password((await fill("acme/app", pre)).stdout)).toStartWith("ghs_101_app_");
  });
});

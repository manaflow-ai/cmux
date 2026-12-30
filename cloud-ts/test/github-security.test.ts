import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import type { CreateThreadRequest, FromControl, MachineInfo, ThreadInfo, ToMachine } from "@cloud-ts/protocol";
import {
  GITHUB_ENV,
  GITHUB_NS,
  GITHUB_PROXY_PLACEHOLDER_TOKEN,
  type GithubMachineStatus,
  type GithubProxyRequest,
  type GithubProxyResponse,
  type GithubThreadOptions,
  type GithubThreadStatus,
  validateGithubProxyRequest,
} from "@cloud-ts/protocol/ext/github";
import {
  GithubLogin,
  executeMacGithubProxy,
  ghAccountInfo,
  ghAccounts,
  githubLoginAccount,
  githubPicker,
  useMyGitHubLogin,
} from "../apps/cmux-bridge/src/github.ts";
import { CloudClient as RealCloudClient } from "../packages/client/src/index.ts";
import { githubFeature, isTransparentEgress, type GithubTokenSource } from "../server/control/src/features/github.ts";
import { gitCredential } from "../server/control/src/features/repos.ts";
import { snapshotHooks } from "../server/control/src/features/snapshot-hooks.ts";
import type { FeatureCtx, RouteHandler, RouteRequest } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { BunSql } from "../server/control/src/sql.ts";
import { API, ENV, WEB, fakeGitHost, fakeGithub } from "./fake-github.ts";
import { git, makeRepo } from "./repo-fixture.ts";
import { removeDir, tempDir } from "./tmp.ts";

const tmp = tempDir("gh-security");
afterAll(() => removeDir(tmp));

describe("security: opt-in default & zero silent harvesting", () => {
  test("default config (useMyGitHubLogin unset) returns false, spawns ZERO gh calls, and sends no tokens", async () => {
    const dir = join(tmp, "opt-in");
    mkdirSync(dir, { recursive: true });
    const logFile = join(dir, "gh-called");
    const fakeGh = join(dir, "gh");
    writeFileSync(fakeGh, `#!/bin/sh\necho "$*" >> "${logFile}"\necho "ghp_SHOULD_NEVER_BE_READ"\n`);
    chmodSync(fakeGh, 0o755);
    const missingSettings = join(dir, "missing.json");
    const emptySettings = join(dir, "empty.json");
    writeFileSync(emptySettings, "{}\n");

    const envMissing = { PATH: process.env.PATH, CMUX_CLOUD_V2_GH: fakeGh, CMUX_NEXT_CONFIG_FILE: missingSettings, CMUX_CLOUD_V2_GIT_IDENTITY: "off" };
    const envEmpty = { ...envMissing, CMUX_NEXT_CONFIG_FILE: emptySettings };

    expect(useMyGitHubLogin(envMissing)).toBe(false);
    expect(useMyGitHubLogin(envEmpty)).toBe(false);

    const login = new GithubLogin({} as CloudClient, envMissing);
    login.warm();
    await Bun.sleep(50);
    expect(login.startFields()).toEqual({ github: { login: "not_carried" } });
    expect(await login.startFieldsSoon()).toEqual({ github: { login: "not_carried" } });

    // Background picker (explicit=false) must NOT invoke gh when opt-in is off!
    const bgPicker = await githubPicker(envEmpty, null, undefined, false, false);
    expect(bgPicker).toEqual({ accounts: [], carried: false, repos: [], truncated: false, query: null });

    // ZERO gh invocations occurred!
    expect(existsSync(logFile)).toBe(false);
  });

  test("when opted in, ONLY inspects single active or pinned github.com account (never GHE/inactive) and sends proxy metadata only", async () => {
    const dir = join(tmp, "single-account");
    mkdirSync(dir, { recursive: true });
    const logFile = join(dir, "gh-calls");
    const fakeGh = join(dir, "gh");
    const status = JSON.stringify({
      hosts: {
        "github.com": [
          { active: false, host: "github.com", login: "personal-alt" },
          { active: true, host: "github.com", login: "octocat" },
        ],
        "ghe.corp.internal": [{ active: true, host: "ghe.corp.internal", login: "corp-admin" }],
      },
    });
    writeFileSync(
      fakeGh,
      `#!/bin/sh
echo "$*" >> "${logFile}"
if [ "$1 $2 $3" = "auth status --json" ]; then echo '${status}'; exit 0; fi
if [ "$1 $2" = "auth token" ]; then
  case "$4 $6" in
    "github.com octocat") echo ghp_octocat ;;
    "github.com personal-alt") echo ghp_alt ;;
    "ghe.corp.internal corp-admin") echo ghp_CORP_SECRET ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exit 1
`,
    );
    chmodSync(fakeGh, 0o755);

    const settings = join(dir, "settings.json");
    writeFileSync(settings, JSON.stringify({ cloud: { useMyGitHubLogin: true } }));
    const env = { PATH: process.env.PATH, CMUX_CLOUD_V2_GH: fakeGh, CMUX_NEXT_CONFIG_FILE: settings, CMUX_CLOUD_V2_GIT_IDENTITY: "off" };

    expect(useMyGitHubLogin(env)).toBe(true);
    expect(ghAccountInfo(env)).toEqual({ host: "github.com", user: "octocat", active: true });

    const login = new GithubLogin({} as CloudClient, env);
    const fields = await login.startFieldsSoon();
    // Proxy mode ONLY: NO raw token leaves the Mac!
    expect(fields).toEqual({ github: { proxy: { proxy: true, user: "octocat", host: "github.com" } } });
    expect(JSON.stringify(fields)).not.toContain("ghp_");

    // `gh auth token` was NEVER even invoked during account discovery or startFields!
    const calls = readFileSync(logFile, "utf8");
    expect(calls).not.toContain("auth token");
    expect(calls).not.toContain("ghe.corp.internal");

    // Explicit `cloud.githubLoginAccount` pins ONLY that github.com user.
    writeFileSync(settings, JSON.stringify({ cloud: { useMyGitHubLogin: true, githubLoginAccount: "personal-alt" } }));
    expect(githubLoginAccount(env)).toBe("personal-alt");
    expect(ghAccounts(env)).toEqual([{ host: "github.com", user: "personal-alt", token: "ghp_alt", active: true }]);
    expect(readFileSync(logFile, "utf8")).not.toContain("ghe.corp.internal");
  });
});

describe("security: control plane hardening", () => {
  function harness(env: Record<string, string | undefined> = ENV, tokenSource?: GithubTokenSource) {
    const nowMs = Date.parse("2026-12-01T00:00:00Z");
    const gh = fakeGithub(() => nowMs);
    const feature = githubFeature({ fetch: gh.fetch, now: () => nowMs, tokenSource });
    const threads = new Map<string, ThreadInfo>();
    const machines = new Map<string, MachineInfo>();
    const sql = new BunSql(":memory:");
    const ctx = {
      sql,
      env,
      control: {
        getThread: (id: string) => threads.get(id),
        listThreads: () => [...threads.values()],
        getMachine: (id: string) => machines.get(id),
      },
      sendToMachine: () => true,
      requestMachine: async () => ({}),
      routeTag: () => "",
      waitUntil: () => {},
    } as unknown as FeatureCtx;
    void feature.init!(ctx);
    const routes = feature.routes!(ctx);
    const call = async <T>(key: string, o: { url?: string; body?: unknown; params?: Record<string, string>; team?: string } = {}) => {
      const url = new URL(o.url ?? "http://cloud.test/x");
      const req = new Request(url, {
        method: key.split(" ")[0],
        body: o.body === undefined ? undefined : JSON.stringify(o.body),
        headers: { accept: "application/json" },
      }) as RouteRequest;
      Object.defineProperty(req, "params", { value: o.params ?? {} });
      const r = routes[key]!;
      const handler: RouteHandler = typeof r === "function" ? r : r.handler;
      const principal = typeof r === "function" ? { kind: "user" as const, userId: "u1", teamId: o.team ?? "t1", role: "admin" as const } : null;
      const res = await handler(req, { principal, url });
      return { status: res.status, body: (await res.json().catch(() => null)) as T };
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
    return { gh, feature, ctx, sql, call, thread };
  }

  test("standalone callback FAILS CLOSED when OAuth clientId/clientSecret are missing (rejects unverified installation_id)", async () => {
    const h = harness({
      ...ENV,
      CLOUD_TS_GITHUB_APP_CLIENT_ID: undefined,
      CLOUD_TS_GITHUB_APP_CLIENT_SECRET: undefined,
    });
    const c = await h.call<{ state: string }>("POST /v1/github/connect");
    expect(c.status).toBe(200);
    const cb = await h.call<{ error?: string }>("GET /v1/github/callback", {
      url: `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${c.body.state}`,
    });
    expect(cb.status).toBe(503);
    expect(cb.body.error).toContain("OAuth credentials");
    // Installation was NOT stored!
    expect(h.sql.all("SELECT * FROM github_installations")).toEqual([]);
  });

  test("mint() passes least-privilege permissions and NEVER requests workflows:write", async () => {
    const h = harness();
    const c = await h.call<{ state: string }>("POST /v1/github/connect");
    const cb = await h.call("GET /v1/github/callback", {
      url: `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${c.body.state}&code=good-code`,
    });
    expect(cb.status).toBe(200);

    // Repo listing uses read-only permissions
    await h.call("GET /v1/github/repos");
    const listReq = h.gh.mintedRequests.at(-1)!;
    expect(listReq.permissions).toEqual({ metadata: "read", contents: "read" });
    expect(listReq.permissions?.workflows).toBeUndefined();

    // Repo credential uses contents/pull_requests/issues write, NEVER workflows:write
    await h.feature.credentialFor({ teamId: "t1", repo: "acme/app" });
    const repoReq = h.gh.mintedRequests.at(-1)!;
    expect(repoReq.repos).toEqual(["app"]);
    expect(repoReq.permissions).toEqual({ metadata: "read", contents: "write", pull_requests: "write", issues: "write" });
    expect(repoReq.permissions?.workflows).toBeUndefined();
  });

  test("App FIRST precedence & NEVER bypasses an explicit team policy denial", async () => {
    const h = harness({ CLOUD_TS_GITHUB_API_URL: API }, async (ask) => {
      if (ask.repo === "acme/covered") return { token: "ghs_app_covered", expiresAt: Date.now() + 3600_000 };
      if (ask.repo === "acme/blocked") return { code: "no_access", detail: "policy_denied", message: "blocked by team policy" };
      return { code: "no_access", detail: "repo_not_granted" };
    });
    const tCovered = h.thread("pol_cov", { repo: { owner: "acme", name: "covered" } });
    const tBlocked = h.thread("pol_blk", { repo: { owner: "acme", name: "blocked" } });
    const tUncovered = h.thread("pol_unc", { repo: { owner: "elsewhere", name: "mine" } });
    for (const id of [tCovered.id, tBlocked.id, tUncovered.id]) {
      const r = await h.call("PUT /v1/github/threads/:id/login", {
        params: { id },
        body: { proxy: { proxy: true, user: "octocat", host: "github.com" } },
      });
      expect(r.status).toBe(200);
    }

    // App wins when covered
    expect(await h.feature.credentialFor({ teamId: "t1", repo: "acme/covered", sessionId: tCovered.sessionId })).toMatchObject({
      source: "app",
      token: "ghs_app_covered",
    });
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: tCovered.id } })).body).toMatchObject({
      source: "app",
      needs: null,
    });

    // Explicit team policy denial MUST NOT be bypassed by Mac reverse proxy!
    await expect(h.feature.credentialFor({ teamId: "t1", repo: "acme/blocked", sessionId: tBlocked.sessionId })).rejects.toMatchObject({
      code: "no_access",
      detail: "policy_denied",
    });
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: tBlocked.id } })).body).toMatchObject({
      source: null,
      needs: "no_access",
    });

    // Uncovered repo (repo_not_granted) falls back to Mac reverse proxy (zero raw tokens!)
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: tUncovered.id } })).body).toMatchObject({
      githubLogin: "carried",
      githubUser: "octocat",
      proxy: true,
      source: "login",
      needs: null,
    });
  });

  test("personal tokens are stripped/ignored, NEVER persisted in SQLite even with CLOUD_TS_SEAL_KEY, and GIT_TOKEN is NEVER in session env", async () => {
    const h = harness({ ...ENV, CLOUD_TS_SEAL_KEY: "0".repeat(64) });
    const t = h.thread("noleak", { repo: { owner: "elsewhere", name: "mine" } });
    const legacyReq = {
      agent: "echo",
      github: { token: "ghp_person", accounts: [{ host: "github.com", user: "octocat", token: "ghp_person", active: true }] },
    } as unknown as CreateThreadRequest & GithubThreadOptions;
    const legacyRes = await h.feature.beforeSessionStart!(
      { thread: t, machine: h.ctx.control.getMachine("m1")!, req: legacyReq },
      h.ctx,
    );
    // Legacy token/accounts are stripped and ignored (never carried or stored).
    expect(legacyRes).toBeUndefined();
    expect(legacyReq.github).toEqual({});
    expect((await h.call<GithubThreadStatus>("GET /v1/github/threads/:id", { params: { id: t.id } })).body).toMatchObject({
      githubLogin: "none",
      githubUser: null,
      source: null,
    });

    // Mac reverse proxy mode sets non-secret metadata only (NEVER GIT_TOKEN).
    const tProxy = h.thread("noleak_proxy", { repo: { owner: "elsewhere", name: "mine" } });
    const res = await h.feature.beforeSessionStart!(
      {
        thread: tProxy,
        machine: h.ctx.control.getMachine("m1")!,
        req: { agent: "echo", github: { proxy: { proxy: true, user: "octocat", host: "github.com" } } } as CreateThreadRequest & GithubThreadOptions,
      },
      h.ctx,
    );
    expect(res?.env?.CLOUD_TS_GITHUB_SESSION).toBe(tProxy.sessionId);
    expect(res?.env?.CLOUD_TS_GITHUB_PROXY).toBe("1");
    expect(res?.env?.GIT_TOKEN).toBeUndefined();
    expect(JSON.stringify(res ?? {})).not.toContain("ghp_person");

    // Verify zero personal login or device rows exist in SQLite sealed table
    const tables = h.sql.all<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'").map((r) => r.name);
    for (const table of tables) {
      const rows = JSON.stringify(h.sql.all(`SELECT * FROM "${table}"`));
      expect(rows).not.toContain("github.logins");
      expect(rows).not.toContain("github.devices");
      expect(rows).not.toContain("ghp_person");
    }
  });

  test("security regressions: PUT .../login rejects raw token/accounts (400), /v1/github/device is gone, onMachineExt token always refuses, provider never returns raw token", async () => {
    const sent: { machineId: string; m: ToMachine }[] = [];
    const nowMs = Date.parse("2026-12-01T00:00:00Z");
    const gh = fakeGithub(() => nowMs);
    const feature = githubFeature({ fetch: gh.fetch, now: () => nowMs });
    const threads = new Map<string, ThreadInfo>();
    const machines = new Map<string, MachineInfo>([
      ["m1", { id: "m1", name: "m1", size: "sm", state: "ready", driver: "local", createdAt: 0, lastActiveAt: 0, pooled: false, teamId: "t1" }],
    ]);
    const sql = new BunSql(":memory:");
    const ctx = {
      sql,
      env: ENV,
      control: {
        getThread: (id: string) => threads.get(id),
        listThreads: () => [...threads.values()],
        getMachine: (id: string) => machines.get(id),
      },
      sendToMachine: (machineId: string, m: ToMachine) => (sent.push({ machineId, m }), true),
      requestMachine: async () => ({}),
      routeTag: () => "",
      waitUntil: () => {},
    } as unknown as FeatureCtx;
    await feature.init!(ctx);
    const routes = feature.routes!(ctx);
    try {
      // 1. POST /v1/github/device and GET /v1/github/device/:pollId are completely gone.
      expect(routes["POST /v1/github/device"]).toBeUndefined();
      expect(routes["GET /v1/github/device/:pollId"]).toBeUndefined();

      // Connect App 101 so acme/app is App-covered.
      const callRoute = async <T>(key: string, o: { url?: string; body?: unknown; params?: Record<string, string> } = {}) => {
        const url = new URL(o.url ?? "http://cloud.test/x");
        const req = new Request(url, {
          method: key.split(" ")[0],
          body: o.body === undefined ? undefined : JSON.stringify(o.body),
          headers: { accept: "application/json" },
        }) as RouteRequest;
        Object.defineProperty(req, "params", { value: o.params ?? {} });
        const r = routes[key]!;
        const handler: RouteHandler = typeof r === "function" ? r : r.handler;
        const principal = typeof r === "function" ? { kind: "user" as const, userId: "u1", teamId: "t1", role: "admin" as const } : null;
        const res = await handler(req, { principal, url });
        return { status: res.status, body: (await res.json().catch(() => null)) as T };
      };
      const conn = await callRoute<{ state: string }>("POST /v1/github/connect");
      expect(
        (await callRoute("GET /v1/github/callback", { url: `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${conn.body.state}&code=good-code` }))
          .status,
      ).toBe(200);

      const t: ThreadInfo = {
        id: "th_reg",
        title: "reg",
        machineId: "m1",
        sessionId: "s_reg",
        agent: "echo",
        model: null,
        createdAt: 0,
        lastSeq: 0,
        status: "idle",
        marks: {},
        teamId: "t1",
        repo: { owner: "acme", name: "app" },
      } as ThreadInfo;
      threads.set(t.id, t);

      // 2. PUT /v1/github/threads/:id/login rejects { token } and { accounts } with HTTP 400.
      const expectedErr = { error: "raw GitHub tokens are not accepted; use Mac GitHub proxy or the cmux GitHub App" };
      const rejToken = await callRoute("PUT /v1/github/threads/:id/login", { params: { id: t.id }, body: { token: "ghp_person" } });
      expect(rejToken.status).toBe(400);
      expect(rejToken.body).toEqual(expectedErr);

      const rejAccounts = await callRoute("PUT /v1/github/threads/:id/login", {
        params: { id: t.id },
        body: { accounts: [{ host: "github.com", user: "octocat", token: "ghp_person", active: true }] },
      });
      expect(rejAccounts.status).toBe(400);
      expect(rejAccounts.body).toEqual(expectedErr);

      const rejMixed = await callRoute("PUT /v1/github/threads/:id/login", {
        params: { id: t.id },
        body: { token: "ghp_person", proxy: { proxy: true, user: "octocat", host: "github.com" } },
      });
      expect(rejMixed.status).toBe(400);
      expect(rejMixed.body).toEqual(expectedErr);

      // 3. onMachineExt type: "token" ALWAYS refuses with code: "no_access" and ZERO token!
      feature.onMachineExt!("m1", { op: "ext", ns: GITHUB_NS, type: "token", id: "req_1", body: { repo: "acme/app", sessionId: t.sessionId } }, ctx);
      const reply = sent.pop()!.m as Extract<ToMachine, { op: "ext" }>;
      expect(reply).toEqual({
        op: "ext",
        ns: GITHUB_NS,
        type: "token.result",
        id: "req_1",
        body: {
          error: "direct VM GitHub token minting has been removed; use transparent egress or Mac reverse proxy",
          code: "no_access",
          repo: "acme/app",
        },
      });
      expect("token" in (reply.body as Record<string, unknown>)).toBe(false);

      // 4. repo.ensure GitCredentialProvider NEVER returns a raw token to a VM (even without transparent egress env).
      const cred = await gitCredential(ctx, { url: `${WEB}/acme/app.git`, teamId: "t1", userId: "u1", sessionId: t.sessionId, machineId: "m1" });
      expect(cred).toBeNull();
    } finally {
      feature.shutdown?.(ctx);
    }
  });
});

describe("security: POST /v1/machines/:id/snapshot invokes snapshotHooks (sealForSnapshot)", () => {
  test("POST /v1/machines/:id/snapshot calls snapshotHooks before snapshotting", async () => {
    const dataDir = join(tmp, "snap-hook");
    const seenHooks: string[] = [];
    const probeHook = async (machineId: string) => {
      seenHooks.push(machineId);
    };
    snapshotHooks.push(probeHook);
    const app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch })],
      env: { ...process.env, ...ENV },
    });
    try {
      const mRes = (await fetch(`${app.url}/v1/machines`, { method: "POST", body: JSON.stringify({ size: "sm" }) }).then((r) => r.json())) as { machine: MachineInfo };
      const snapRes = await fetch(`${app.url}/v1/machines/${mRes.machine.id}/snapshot`, { method: "POST", body: "{}" });
      expect(snapRes.status).toBe(200);
      expect(seenHooks).toContain(mRes.machine.id);
    } finally {
      const idx = snapshotHooks.indexOf(probeHook);
      if (idx >= 0) snapshotHooks.splice(idx, 1);
      app.stop();
    }
  }, 30_000);
});

describe("security: Mac reverse proxy validation & end-to-end zero-token flow", () => {
  test("Mac reverse proxy rejects cross-repo, /user/keys, path traversal, dangerous GraphQL, and redirects with 403", async () => {
    let upstreamCalls = 0;
    const fakeUpstream = async (url: string, init?: RequestInit): Promise<Response> => {
      upstreamCalls++;
      const u = new URL(url);
      if (u.pathname === "/repos/acme/app/redirect") {
        return new Response(null, { status: 302, headers: { location: "https://evil.example/steal" } });
      }
      const auth = new Headers(init?.headers).get("authorization");
      return Response.json(
        { ok: true, url, authSeenOnMacOnly: auth === "Bearer ghp_mac_only_secret" },
        {
          status: 200,
          headers: {
            "set-cookie": "session=secret",
            "www-authenticate": 'Bearer realm="secret"',
            "x-safe": "kept",
          },
        },
      );
    };

    const run = (req: Partial<GithubProxyRequest>) =>
      executeMacGithubProxy(
        {
          id: "r1",
          sessionId: "s1",
          repo: "acme/app",
          kind: "api",
          method: "GET",
          path: "/repos/acme/app/pulls",
          query: "",
          headers: { authorization: "Bearer attacker-spoofed", cookie: "bad=1" },
          ...req,
        },
        {
          allowedRepos: ["acme/app"],
          user: "octocat",
          host: "github.com",
          getToken: async () => "ghp_mac_only_secret",
          fetch: fakeUpstream,
        },
      );

    // Allowed repo API succeeds; token injected ONLY on Mac outbound fetch; sensitive response headers stripped
    const ok = await run({ path: "/repos/acme/app/pulls" });
    expect(ok.status).toBe(200);
    expect(ok.headers["set-cookie"]).toBeUndefined();
    expect(ok.headers["www-authenticate"]).toBeUndefined();
    expect(ok.headers["x-safe"]).toBe("kept");
    const parsed = JSON.parse(Buffer.from(ok.bodyBase64!, "base64").toString("utf8"));
    expect(parsed.authSeenOnMacOnly).toBe(true);
    expect(JSON.stringify(ok)).not.toContain("ghp_mac_only_secret");

    // Allowed scoped GraphQL succeeds
    const gqlOk = await run({
      method: "POST",
      path: "/repos/acme/app/graphql",
      bodyBase64: Buffer.from(JSON.stringify({ query: 'query { repository(owner: "acme", name: "app") { pullRequests(first: 1) { nodes { number } } } }' })).toString("base64"),
    });
    expect(gqlOk.status).toBe(200);

    const callsBeforeDenies = upstreamCalls;

    // Cross-repo API -> 403
    expect((await run({ repo: "other/repo", path: "/repos/other/repo/pulls" })).status).toBe(403);
    expect((await run({ repo: "acme/app", path: "/repos/other/repo/pulls" })).status).toBe(403);

    // Account / key / org endpoints -> 403
    expect((await run({ path: "/user" })).status).toBe(403);
    expect((await run({ path: "/user/keys" })).status).toBe(403);
    expect((await run({ path: "/user/gpg_keys" })).status).toBe(403);
    expect((await run({ path: "/orgs/acme/members" })).status).toBe(403);

    // Path traversal (raw and URL-encoded) -> 403
    expect((await run({ path: "/repos/acme/app/../../user/keys" })).status).toBe(403);
    expect((await run({ path: "/repos/acme/app/%2e%2e/%2e%2e/user/keys" })).status).toBe(403);
    expect((await run({ kind: "git", method: "GET", path: "/acme/app.git/../../other/repo.git/info/refs", query: "service=git-upload-pack" })).status).toBe(403);

    // Cross-repo git -> 403
    expect((await run({ kind: "git", method: "GET", repo: "other/repo", path: "/other/repo.git/info/refs", query: "service=git-upload-pack" })).status).toBe(403);
    expect((await run({ kind: "git", method: "GET", repo: "acme/app", path: "/other/repo.git/info/refs", query: "service=git-upload-pack" })).status).toBe(403);

    // Dangerous GraphQL (cross-repo, viewer keys, mutations) -> 403
    expect(
      (
        await run({
          method: "POST",
          path: "/repos/acme/app/graphql",
          bodyBase64: Buffer.from(JSON.stringify({ query: "query { viewer { sshKeys(first: 10) { nodes { key } } } }" })).toString("base64"),
        })
      ).status,
    ).toBe(403);
    expect(
      (
        await run({
          method: "POST",
          path: "/repos/acme/app/graphql",
          bodyBase64: Buffer.from(JSON.stringify({ query: 'query { repository(owner: "other", name: "secret") { name } }' })).toString("base64"),
        })
      ).status,
    ).toBe(403);

    // Zero upstream calls were made for any of the blocked requests!
    expect(upstreamCalls).toBe(callsBeforeDenies);

    // Upstream redirect -> blocked with 403!
    const redir = await run({ path: "/repos/acme/app/redirect" });
    expect(redir.status).toBe(403);
    expect(redir.error).toContain("redirect");

    // Pure protocol validator checks
    expect(validateGithubProxyRequest({ repo: "acme/app", kind: "git", method: "GET", path: "/acme/app.git/info/refs", query: "service=git-upload-pack" }, ["acme/app"]).ok).toBe(true);
    expect(validateGithubProxyRequest({ repo: "acme/app", kind: "git", method: "GET", path: "/acme/app.git/info/refs", query: "service=evil" }, ["acme/app"]).ok).toBe(false);
  });

  test("end-to-end Mac reverse proxy: VM clones private repo & calls API with ZERO tokens in VM or control plane; offline Mac returns 503", async () => {
    const dataDir = join(tmp, "e2e-proxy-data");
    const hostRoot = join(tmp, "e2e-proxy-git");
    const src = makeRepo(join(hostRoot, "src"), "acme", "private-app");
    git(hostRoot, "clone", "-q", "--bare", src.dir, join(hostRoot, "acme", "private-app.git"));

    const MAC_TOKEN = "ghp_STRICTLY_ON_MAC_ONLY_999";
    const gitHost = fakeGitHost(hostRoot, (repo, pw) => repo === "acme/private-app" && pw === MAC_TOKEN);
    const apiServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(req) {
        const u = new URL(req.url);
        if (req.headers.get("authorization") !== `Bearer ${MAC_TOKEN}`) return Response.json({ message: "Unauthorized" }, { status: 401 });
        if (u.pathname === "/repos/acme/private-app/pulls") return Response.json([{ number: 42, title: "Zero-token PR" }]);
        return Response.json({ message: "not found" }, { status: 404 });
      },
    });

    const app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch, proxyConnectWaitMs: 300 })],
      env: { ...process.env, CLOUD_TS_GITHUB_WEB_URL: "https://github.com" },
    });

    const wireLog: string[] = [];
    const client = new RealCloudClient({ baseUrl: app.url });
    let live: ReturnType<RealCloudClient["live"]> | null = null;
    try {
      // 1. Start thread with Mac proxy mode (NO token sent!)
      const startBody: CreateThreadRequest & GithubThreadOptions = {
        agent: "echo",
        prompt: "Reply with exactly: ok",
        repo: { owner: "acme", name: "private-app" },
        github: { proxy: { proxy: true, user: "octocat", host: "github.com" } },
      };
      const created = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify(startBody) }).then((r) => r.json())) as { thread: ThreadInfo };
      const threadId = created.thread.id;

      // 2. Connect Mac bridge live socket & register as Mac proxy for this thread
      live = client.live((m: FromControl) => {
        wireLog.push(JSON.stringify(m));
        if (m.op === "ext" && m.ns === GITHUB_NS && m.type === "proxy.request") {
          const req = m.body as GithubProxyRequest;
          void executeMacGithubProxy(req, {
            allowedRepos: ["acme/private-app"],
            user: "octocat",
            host: "github.com",
            getToken: async () => MAC_TOKEN,
            webBase: gitHost.url,
            apiBase: `http://127.0.0.1:${apiServer.port}`,
          }).then((res: GithubProxyResponse) => {
            wireLog.push(JSON.stringify(res));
            live?.send({ op: "ext", ns: GITHUB_NS, type: "proxy.response", id: m.id, body: res });
          });
        }
      });
      live.send({ op: "ext", ns: GITHUB_NS, type: "proxy.register", body: { threadIds: [threadId], user: "octocat", host: "github.com" } });

      // Wait for thread start to finish
      const deadline = Date.now() + 25_000;
      while (app.control.getThread(threadId)!.marks.turn_end === undefined) {
        if (Date.now() > deadline) throw new Error("thread did not start");
        await Bun.sleep(10);
      }
      const thread = app.control.getThread(threadId)!;

      // Verify thread status reports proxy mode & zero tokens anywhere in control plane DB or wire log
      const st = (await fetch(`${app.url}/v1/github/threads/${threadId}`).then((r) => r.json())) as GithubThreadStatus;
      expect(st).toMatchObject({ githubLogin: "carried", githubUser: "octocat", proxy: true, source: "login", needs: null });

      // Verify machine started loopback proxy & wrote ZERO hosts.yml to disk
      const mStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(thread.machineId!, GITHUB_NS, "status");
      expect(mStatus.proxyUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);
      expect(existsSync(join(mStatus.ghConfigDir, "hosts.yml"))).toBe(false);

      // Verify git ls-remote https://github.com/acme/private-app.git works through loopback proxy -> control plane -> Mac proxy!
      const ls = await app.control.exec(thread.machineId!, [
        "/bin/sh",
        "-c",
        `export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 CLOUD_TS_GITHUB_SESSION=${thread.sessionId}; git ls-remote https://github.com/acme/private-app.git`,
      ]);
      expect(ls.code).toBe(0);
      expect(ls.stdout).toContain("refs/heads/main");
      expect(gitHost.seen.some((s) => s.repo === "acme/private-app" && s.password === MAC_TOKEN)).toBe(true);

      // Verify GitHub API for allowed repo succeeds via loopback proxy
      const apiOk = await fetch(`${mStatus.proxyUrl}/api/repos/acme/private-app/pulls`, {
        headers: { "x-cmux-github-session": thread.sessionId },
      });
      expect(apiOk.status).toBe(200);
      expect(await apiOk.json()).toEqual([{ number: 42, title: "Zero-token PR" }]);

      // Verify cross-repo & /user/keys are blocked with 403!
      const crossRepo = await fetch(`${mStatus.proxyUrl}/api/repos/other/secret/pulls`, {
        headers: { "x-cmux-github-session": thread.sessionId },
      });
      expect(crossRepo.status).toBe(403);
      const userKeys = await fetch(`${mStatus.proxyUrl}/api/user/keys`, {
        headers: { "x-cmux-github-session": thread.sessionId },
      });
      expect(userKeys.status).toBe(403);

      // Verify MAC_TOKEN NEVER appeared on wire between control plane & Mac or in SQLite!
      expect(wireLog.join("\n")).not.toContain(MAC_TOKEN);
      expect(JSON.stringify([app.sql.all("SELECT * FROM threads"), app.sql.all("SELECT * FROM events")])).not.toContain(MAC_TOKEN);

      // Disconnect Mac -> subsequent proxy request returns clean 503!
      live.close();
      live = null;
      await Bun.sleep(100);
      const offline = await fetch(`${mStatus.proxyUrl}/api/repos/acme/private-app/pulls`, {
        headers: { "x-cmux-github-session": thread.sessionId },
      });
      expect(offline.status).toBe(503);
      expect(await offline.text()).toContain("Your Mac is offline");
    } finally {
      live?.close();
      app.stop();
      gitHost.stop();
      apiServer.stop(true);
    }
  }, 60_000);
});

describe("security: PlatformEdge (CLOUD_TS_GITHUB_EDGE_URL) zero-token zero-expiry routing", () => {
  test("machine routes git smart-HTTP and gh API straight through PlatformEdge with zero GitHub tokens on VM", async () => {
    const dataDir = join(tmp, "edge-data");
    const hostRoot = join(tmp, "edge-git");
    const src = makeRepo(join(hostRoot, "src"), "acme", "edge-repo");
    git(hostRoot, "clone", "-q", "--bare", src.dir, join(hostRoot, "acme", "edge-repo.git"));

    // Simulated PlatformEdge server handling both /git/* (GitHubEgress) and /api/* (GitHubApiEgress)
    const innerGit = fakeGitHost(hostRoot, () => true);
    const edgeSeen: string[] = [];
    const edgeServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(req) {
        const u = new URL(req.url);
        edgeSeen.push(`${req.method} ${u.pathname}${u.search}`);
        if (u.pathname.startsWith("/v1/cloud/github/git/")) {
          const rest = u.pathname.slice("/v1/cloud/github/git".length);
          const body = req.method !== "GET" && req.method !== "HEAD" ? await req.arrayBuffer() : undefined;
          const headers = new Headers(req.headers);
          headers.set("authorization", `Basic ${Buffer.from("x-access-token:edge-injected").toString("base64")}`);
          return fetch(`${innerGit.url}${rest}${u.search}`, { method: req.method, headers, body });
        }
        if (u.pathname === "/v1/cloud/github/api/repos/acme/edge-repo/pulls") {
          return Response.json([{ number: 7, title: "Via PlatformEdge" }]);
        }
        return new Response("not found", { status: 404 });
      },
    });

    const app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch })],
      env: {
        ...process.env,
        CLOUD_TS_GITHUB_EDGE_URL: `http://127.0.0.1:${edgeServer.port}/v1/cloud/github`,
      },
    });

    try {
      const mRes = (await fetch(`${app.url}/v1/machines`, { method: "POST", body: JSON.stringify({ size: "sm" }) }).then((r) => r.json())) as { machine: MachineInfo };
      const deadline = Date.now() + 20_000;
      while (!app.control.isLinked(mRes.machine.id)) {
        if (Date.now() > deadline) throw new Error("machine did not link");
        await Bun.sleep(10);
      }
      const mStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      expect(mStatus.proxyUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);
      expect(existsSync(join(mStatus.ghConfigDir, "hosts.yml"))).toBe(false);

      // git ls-remote https://github.com/acme/edge-repo.git routes straight through PlatformEdge with ZERO tokens!
      const ls = await app.control.exec(mRes.machine.id, [
        "/bin/sh",
        "-c",
        "unset GH_TOKEN GITHUB_TOKEN GIT_TOKEN; export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0; git ls-remote https://github.com/acme/edge-repo.git",
      ]);
      expect(ls.code).toBe(0);
      expect(ls.stdout).toContain("refs/heads/main");
      expect(edgeSeen.some((l) => l.includes("/v1/cloud/github/git/acme/edge-repo.git/info/refs"))).toBe(true);

      // gh wrapper routes `gh api` straight through PlatformEdge with ZERO GH_TOKEN in env!
      const fakeBin = join(dataDir, "fakebin");
      mkdirSync(fakeBin, { recursive: true });
      writeFileSync(
        join(fakeBin, "gh"),
        `#!/bin/sh\necho "GH_TOKEN=$GH_TOKEN API=$GITHUB_API_URL ARGS=$*"\n`,
      );
      chmodSync(join(fakeBin, "gh"), 0o755);
      const ghRun = await app.control.exec(mRes.machine.id, [
        "/bin/sh",
        "-c",
        `unset GH_TOKEN GITHUB_TOKEN; export GH_CONFIG_DIR=/nonexistent PATH="${mStatus.binDir}:${fakeBin}:/usr/bin:/bin"; gh api repos/acme/edge-repo/pulls`,
      ]);
      expect(ghRun.code).toBe(0);
      expect(ghRun.stdout).toContain("GH_TOKEN= ");
      expect(ghRun.stdout).toContain(`ARGS=api ${mStatus.proxyUrl}/api/repos/acme/edge-repo/pulls`);

      // Direct fetch to loopback proxy /api reaches PlatformEdge GitHubApiEgress
      const apiRes = await fetch(`${mStatus.proxyUrl}/api/repos/acme/edge-repo/pulls`);
      expect(apiRes.status).toBe(200);
      expect(await apiRes.json()).toEqual([{ number: 7, title: "Via PlatformEdge" }]);
    } finally {
      app.stop();
      innerGit.stop();
      edgeServer.stop(true);
    }
  }, 60_000);

  test("no git tokens in plain SQLite: legacy github.logins rows purged on init and environments never persist plaintext gitToken", async () => {
    const { environments } = await import("../server/control/src/features/environments.ts");
    const { repos } = await import("../server/control/src/features/repos.ts");
    const dataDir = mkdtempSync(join(tmpdir(), "cloud-ts-sec-sqlite-"));
    const sealKey = "test-seal-key-for-sqlite-hardening-32bytes";

    // First boot: create an environment with a gitToken and secret env var, and plant a legacy github.logins sealed row.
    const app1 = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch }), environments, repos],
      env: { ...process.env, CLOUD_TS_SEAL_KEY: sealKey },
    });
    let envId = "";
    try {
      const make = (env: Record<string, string>) =>
        fetch(`${app1.url}/v1/environments`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ name: "sqlite-sec-env", setup: "", env, gitToken: "ghp_NeverStoreThisInPlainSqlite123456", build: false }),
        });
      // A variable named like a secret is refused, its value not repeated, and nothing of it is kept.
      const refused = await make({ SECRET_API_KEY: "super-secret-env-val" });
      expect(refused.status).toBe(400);
      expect(await refused.text()).not.toContain("super-secret-env-val");
      expect(app1.control.ctx.sql.all("SELECT id FROM env_environments")).toEqual([]);

      // One whose name does not say so may still hold one: its value is sealed as well.
      const res = await make({ BUILD_FLAVOR: "super-secret-env-val" });
      expect(res.status).toBe(200);
      const body = (await res.json()) as { environment: { id: string; hasGitToken: boolean } };
      envId = body.environment.id;
      expect(body.environment.hasGitToken).toBe(true);

      // Wait briefly for background waitUntil sealed writes to flush.
      await Bun.sleep(50);

      // Verify raw env_environments JSON contains NEITHER the gitToken NOR the env secret value.
      const envRows = app1.control.ctx.sql.all<{ json: string }>("SELECT json FROM env_environments");
      const dump = envRows.map((r) => r.json).join("\n");
      expect(dump).not.toContain("ghp_NeverStoreThisInPlainSqlite123456");
      expect(dump).not.toContain("super-secret-env-val");

      // Verify sealed table holds ciphertext, never plaintext.
      const sealedRows = app1.control.ctx.sql.all<{ store: string; k: string; v: string }>("SELECT store, k, v FROM sealed");
      expect(sealedRows.some((r) => r.store === "env.gitTokens" && r.k === envId)).toBe(true);
      expect(sealedRows.map((r) => r.v).join("\n")).not.toContain("ghp_NeverStoreThisInPlainSqlite123456");
      expect(sealedRows.map((r) => r.v).join("\n")).not.toContain("super-secret-env-val");

      // Plant legacy github.logins and github.devices rows in `sealed` and a legacy plaintext gitToken in `env_environments` to test startup scrubbing.
      app1.control.ctx.sql.run("INSERT OR REPLACE INTO sealed (store, k, v, at) VALUES ('github.logins', 'sess_old', 'stale-ciphertext', ?)", Date.now());
      app1.control.ctx.sql.run("INSERT OR REPLACE INTO sealed (store, k, v, at) VALUES ('github.devices', 'dev_old', 'stale-device', ?)", Date.now());
      const cur = JSON.parse(envRows[0]!.json) as Record<string, unknown>;
      cur.gitToken = "ghp_LegacyPlaintextToken9876543210";
      app1.control.ctx.sql.run("UPDATE env_environments SET json = ? WHERE id = ?", JSON.stringify(cur), envId);
    } finally {
      app1.stop();
    }

    // Second boot against the same SQLite DB: legacy github.logins/github.devices purged AND legacy plaintext gitToken scrubbed.
    const app2 = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch }), environments, repos],
      env: { ...process.env, CLOUD_TS_SEAL_KEY: sealKey },
    });
    try {
      const legacyLogins = app2.control.ctx.sql.all<{ k: string }>("SELECT k FROM sealed WHERE store IN ('github.logins', 'github.devices')");
      expect(legacyLogins).toHaveLength(0);

      const scrubbedRows = app2.control.ctx.sql.all<{ json: string }>("SELECT json FROM env_environments");
      expect(scrubbedRows.map((r) => r.json).join("\n")).not.toContain("ghp_LegacyPlaintextToken9876543210");
    } finally {
      app2.stop();
      rmSync(dataDir, { recursive: true, force: true });
    }
  }, 30_000);

  test("split GIT/API edge URLs work, active Mac proxy takes precedence for its repo, and 401 auth.unauthenticated disables edge cleanly", async () => {
    const dataDir = join(tmp, "edge-split-data");
    const edgeSeen: string[] = [];
    let forceEdgeUnauth = false;
    const edgeServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(req) {
        const u = new URL(req.url);
        edgeSeen.push(`${req.method} ${u.pathname}`);
        if (forceEdgeUnauth) {
          return Response.json(
            { ok: false, error: { code: "auth.unauthenticated", message: "this machine's platform edge token is not valid" } },
            { status: 401 },
          );
        }
        if (u.pathname === "/v1/cloud/github/api/repos/acme/app-repo/pulls") {
          return Response.json([{ number: 11, source: "platform-edge" }]);
        }
        return new Response("not found", { status: 404 });
      },
    });

    const app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [githubFeature({ fetch: fakeGithub(Date.now).fetch })],
      env: {
        ...process.env,
        CLOUD_TS_GITHUB_GIT_EDGE_URL: `http://127.0.0.1:${edgeServer.port}/v1/cloud/git/github.com`,
        CLOUD_TS_GITHUB_API_EDGE_URL: `http://127.0.0.1:${edgeServer.port}/v1/cloud/github/api`,
      },
    });

    try {
      const mRes = (await fetch(`${app.url}/v1/machines`, { method: "POST", body: JSON.stringify({ size: "sm" }) }).then((r) => r.json())) as { machine: MachineInfo };
      const deadline = Date.now() + 20_000;
      while (!app.control.isLinked(mRes.machine.id)) {
        if (Date.now() > deadline) throw new Error("machine did not link");
        await Bun.sleep(10);
      }

      // Register a Mac reverse proxy session for `alice/mac-repo` on the same machine that has PlatformEdge configured.
      await app.control.ctx.requestMachine(mRes.machine.id, GITHUB_NS, "proxy.session", {
        sessionId: "sess_mac_1",
        repo: "alice/mac-repo",
        user: "alice",
        host: "github.com",
        enabled: true,
      });

      const mStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      expect(mStatus.proxyUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);

      // 1. Non-proxy repo routes to split PlatformEdge API URL (`/v1/cloud/github/api/repos/acme/app-repo/pulls`).
      const appRes = await fetch(`${mStatus.proxyUrl}/api/repos/acme/app-repo/pulls`);
      expect(appRes.status).toBe(200);
      expect(await appRes.json()).toEqual([{ number: 11, source: "platform-edge" }]);
      expect(edgeSeen).toContain("GET /v1/cloud/github/api/repos/acme/app-repo/pulls");

      // 2. Mac proxy repo does NOT hit PlatformEdge — it relays to the control plane (403 here since sess_mac_1 has no thread).
      const beforeCount = edgeSeen.length;
      const macRes = await fetch(`${mStatus.proxyUrl}/api/repos/alice/mac-repo/pulls`);
      expect(macRes.status).toBe(403);
      expect(await macRes.text()).toContain("session does not belong to this machine");
      expect(edgeSeen.length).toBe(beforeCount);

      // 3. Remove the Mac proxy session, then simulate a pre-existing VM whose PlatformEdge returns 401 auth.unauthenticated.
      await app.control.ctx.requestMachine(mRes.machine.id, GITHUB_NS, "proxy.session", {
        sessionId: "sess_mac_1",
        enabled: false,
      });
      forceEdgeUnauth = true;
      const unauthRes = await fetch(`${mStatus.proxyUrl}/api/repos/acme/app-repo/pulls`);
      expect(unauthRes.status).toBe(401);

      // Edge should now be disabled cleanly so gitconfig no longer rewrites https://github.com/ to loopback.
      const afterStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      expect(afterStatus.proxyUrl).toBeNull();
    } finally {
      app.stop();
      edgeServer.stop(true);
    }
  }, 60_000);
});

describe("security: transparent network-boundary GitHub egress (CLOUD_TS_GITHUB_TRANSPARENT_EGRESS=1)", () => {
  test("isTransparentEgress parses truthy flags, machineEnv forwards it, and provider suppresses raw App tokens for repo.ensure", async () => {
    expect(isTransparentEgress({ [GITHUB_ENV.transparentEgress]: "1" })).toBe(true);
    expect(isTransparentEgress({ [GITHUB_ENV.transparentEgress]: "true" })).toBe(true);
    expect(isTransparentEgress({ [GITHUB_ENV.transparentEgress]: "ON" })).toBe(true);
    expect(isTransparentEgress({ [GITHUB_ENV.transparentEgress]: "0" })).toBe(false);
    expect(isTransparentEgress({ [GITHUB_ENV.transparentEgress]: "false" })).toBe(false);
    expect(isTransparentEgress({})).toBe(false);

    const makeHarness = async (transparent: boolean) => {
      const gh = fakeGithub(() => Date.parse("2026-12-01T00:00:00Z"));
      const feature = githubFeature({ fetch: gh.fetch, now: () => Date.parse("2026-12-01T00:00:00Z") });
      const sql = new BunSql(":memory:");
      const ctx = {
        sql,
        env: {
          ...ENV,
          ...(transparent ? { [GITHUB_ENV.transparentEgress]: "1" } : {}),
        },
        control: {
          getThread: () => undefined,
          listThreads: () => [],
          getMachine: () => undefined,
        },
        sendToMachine: () => true,
        requestMachine: async () => ({}),
        routeTag: () => "",
        waitUntil: () => {},
      } as unknown as FeatureCtx;
      await feature.init!(ctx);
      const routes = feature.routes!(ctx);
      const call = async (key: string, url = "http://cloud.test/x") => {
        const u = new URL(url);
        const r = routes[key]!;
        const handler: RouteHandler = typeof r === "function" ? r : r.handler;
        const principal = typeof r === "function" ? { kind: "user" as const, userId: "u1", teamId: "t1", role: "admin" as const } : null;
        const req = new Request(u, { method: key.split(" ")[0], headers: { accept: "application/json" } }) as RouteRequest;
        Object.defineProperty(req, "params", { value: {} });
        return handler(req, { principal, url: u });
      };
      const conn = (await (await call("POST /v1/github/connect")).json()) as { state: string };
      const cb = await call("GET /v1/github/callback", `http://cloud.test/v1/github/callback?installation_id=101&setup_action=install&state=${conn.state}&code=good-code`);
      expect(cb.status).toBe(200);
      return { feature, ctx };
    };

    const transparentH = await makeHarness(true);
    const normalH = await makeHarness(false);
    const dummyMachine: MachineInfo = { id: "m1", name: "m1", size: "sm", state: "ready", driver: "local", createdAt: 0, lastActiveAt: 0, pooled: false, teamId: "t1" };
    try {
      const transparentEnv = await transparentH.feature.machineEnv!(dummyMachine, transparentH.ctx);
      expect(transparentEnv).toMatchObject({
        [GITHUB_ENV.transparentEgress]: "1",
      });
      const normalEnv = await normalH.feature.machineEnv!(dummyMachine, normalH.ctx);
      expect(normalEnv[GITHUB_ENV.transparentEgress]).toBeUndefined();

      // Provider NEVER returns raw App tokens to VMs (neither with nor without transparent egress flag).
      const transparentCred = await gitCredential(transparentH.ctx, {
        url: `${WEB}/acme/app.git`,
        teamId: "t1",
        userId: "u1",
      });
      expect(transparentCred).toBeNull();

      const normalCred = await gitCredential(normalH.ctx, {
        url: `${WEB}/acme/app.git`,
        teamId: "t1",
        userId: "u1",
      });
      expect(normalCred).toBeNull();
    } finally {
      transparentH.feature.shutdown?.(transparentH.ctx);
      normalH.feature.shutdown?.(normalH.ctx);
    }
  });

  test("VM leaves https://github.com/ unrewritten, suppresses git credential get, passes sentinel GH_TOKEN in gh wrapper, and coexists with Mac proxy per-repo", async () => {
    const dataDir = join(tmp, "transparent-egress-data");
    let tokenSourceCalls = 0;
    const app = await start({
      port: 0,
      dataDir,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      features: [
        githubFeature({
          fetch: fakeGithub(Date.now).fetch,
          tokenSource: async () => {
            tokenSourceCalls++;
            return { token: "ghs_should_never_enter_vm", expiresAt: Date.now() + 3600_000 };
          },
        }),
      ],
      env: {
        ...process.env,
        CLOUD_TS_GITHUB_WEB_URL: "https://github.com",
        [GITHUB_ENV.transparentEgress]: "1",
      },
    });

    try {
      const mRes = (await fetch(`${app.url}/v1/machines`, { method: "POST", body: JSON.stringify({ size: "sm" }) }).then((r) => r.json())) as { machine: MachineInfo };
      const deadline = Date.now() + 20_000;
      while (!app.control.isLinked(mRes.machine.id)) {
        if (Date.now() > deadline) throw new Error("machine did not link");
        await Bun.sleep(10);
      }

      const mStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      // 1. No loopback proxy started when no Mac proxy session is active.
      expect(mStatus.proxyUrl).toBeNull();
      expect(existsSync(join(mStatus.ghConfigDir, "hosts.yml"))).toBe(false);

      const home = (await app.control.exec(mRes.machine.id, ["/bin/sh", "-c", 'echo "$CLOUD_TS_HOME"'])).stdout.trim();
      const gitConfigPath = join(home, ".cloud-ts", "github", "gitconfig");
      expect(readFileSync(gitConfigPath, "utf8")).not.toContain("insteadOf");

      // 2. git-credential-cloud-ts get returns empty and NEVER pulls a raw token from the control plane.
      const credGet = await app.control.exec(mRes.machine.id, [
        "/bin/sh",
        "-c",
        `printf 'protocol=https\\nhost=github.com\\npath=acme/app.git\\n\\n' | "${mStatus.binDir}/git-credential-cloud-ts" get`,
      ]);
      expect(credGet.code).toBe(0);
      expect(credGet.stdout.trim()).toBe("");
      expect(tokenSourceCalls).toBe(0);

      // 3. Machine env exports the non-secret sentinel GH_TOKEN=cmux-egress-proxy so Cloud terminals
      //    (even when /etc/profile.d prepends /opt/cmux/github/bin/gh) bypass legacy cmux github token
      //    minting, while the gh wrapper still skips /opt/cmux/github/bin and unsets GH_TOKEN for Mac proxy.
      const envCheck = await app.control.exec(mRes.machine.id, ["/bin/sh", "-c", 'printf "%s" "${GH_TOKEN:-}"']);
      expect(envCheck.code).toBe(0);
      expect(envCheck.stdout).toBe(GITHUB_PROXY_PLACEHOLDER_TOKEN);

      const fakeBin = join(dataDir, "fakebin-transparent");
      mkdirSync(fakeBin, { recursive: true });
      writeFileSync(
        join(fakeBin, "gh"),
        `#!/bin/sh\necho "GH_TOKEN=$GH_TOKEN API=$GITHUB_API_URL ARGS=$*"\n`,
      );
      chmodSync(join(fakeBin, "gh"), 0o755);

      const runGh = (args: string, extraEnv = "") =>
        app.control.exec(mRes.machine.id, [
          "/bin/sh",
          "-c",
          `unset GITHUB_TOKEN GITHUB_API_URL; ${extraEnv} export GH_CONFIG_DIR=/nonexistent PATH="${mStatus.binDir}:${fakeBin}:/usr/bin:/bin"; gh ${args}`,
        ]);

      const prCreate = await runGh('pr create --title "Ship it" --body "Transparent" -R acme/app');
      expect(prCreate.code).toBe(0);
      expect(prCreate.stdout.trim()).toBe(`GH_TOKEN=${GITHUB_PROXY_PLACEHOLDER_TOKEN} API= ARGS=pr create --title Ship it --body Transparent -R acme/app`);
      expect(prCreate.stdout).not.toMatch(/gh[ps]_/);

      const issueList = await runGh("issue list -R acme/app --state open");
      expect(issueList.code).toBe(0);
      expect(issueList.stdout.trim()).toBe(`GH_TOKEN=${GITHUB_PROXY_PLACEHOLDER_TOKEN} API= ARGS=issue list -R acme/app --state open`);

      const ghApi = await runGh("api repos/acme/app/pulls");
      expect(ghApi.code).toBe(0);
      expect(ghApi.stdout.trim()).toBe(`GH_TOKEN=${GITHUB_PROXY_PLACEHOLDER_TOKEN} API= ARGS=api repos/acme/app/pulls`);
      expect(tokenSourceCalls).toBe(0);

      // 4. Coexistence with Mac reverse proxy: ONLY alice/mac-repo gets rewritten in p.gitConfig; acme/app stays direct!
      await app.control.ctx.requestMachine(mRes.machine.id, GITHUB_NS, "proxy.session", {
        sessionId: "sess_mac_coexist",
        repo: "alice/mac-repo",
        user: "alice",
        host: "github.com",
        enabled: true,
      });

      const coexistStatus = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      expect(coexistStatus.proxyUrl).toMatch(/^http:\/\/127\.0\.0\.1:\d+$/);

      const coexistGitCfg = readFileSync(gitConfigPath, "utf8");
      expect(coexistGitCfg).toContain(`[url "${coexistStatus.proxyUrl}/git/github.com/alice/mac-repo.git"]`);
      expect(coexistGitCfg).toContain('insteadOf = "https://github.com/alice/mac-repo.git"');
      expect(coexistGitCfg).toContain(`[url "${coexistStatus.proxyUrl}/git/github.com/alice/mac-repo"]`);
      expect(coexistGitCfg).toContain('insteadOf = "https://github.com/alice/mac-repo"');
      // Must NOT write a blanket https://github.com/ rewrite!
      expect(coexistGitCfg).not.toContain('insteadOf = "https://github.com/"');
      expect(coexistGitCfg).not.toContain("acme/app");

      // Inside the Mac proxy session: alice/mac-repo uses Mac proxy, while acme/app still uses transparent egress!
      const macGh = await runGh("api repos/alice/mac-repo/pulls -R alice/mac-repo", "export CLOUD_TS_GITHUB_SESSION=sess_mac_coexist;");
      expect(macGh.code).toBe(0);
      expect(macGh.stdout).toContain(`API=${coexistStatus.proxyUrl}/api`);
      expect(macGh.stdout).toContain(`ARGS=api ${coexistStatus.proxyUrl}/api/repos/alice/mac-repo/pulls -R alice/mac-repo`);

      const appGh = await runGh("pr list -R acme/app", "export CLOUD_TS_GITHUB_SESSION=sess_mac_coexist;");
      expect(appGh.code).toBe(0);
      expect(appGh.stdout.trim()).toBe(`GH_TOKEN=${GITHUB_PROXY_PLACEHOLDER_TOKEN} API= ARGS=pr list -R acme/app`);

      // Disabling the Mac proxy session tears down the loopback rewrite cleanly.
      await app.control.ctx.requestMachine(mRes.machine.id, GITHUB_NS, "proxy.session", {
        sessionId: "sess_mac_coexist",
        enabled: false,
      });
      const afterDisable = await app.control.ctx.requestMachine<GithubMachineStatus>(mRes.machine.id, GITHUB_NS, "status");
      expect(afterDisable.proxyUrl).toBeNull();
      expect(readFileSync(gitConfigPath, "utf8")).not.toContain("insteadOf");
    } finally {
      app.stop();
    }
  }, 60_000);
});

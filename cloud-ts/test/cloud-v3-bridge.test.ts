import { afterAll, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CloudClient } from "@cloud-ts/client";
import type { ThreadInfo } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { CloudV3Bridge } from "../apps/cmux-bridge/src/cloud-v3.ts";
import { resolveBridgeTermTarget } from "../apps/cmux-bridge/src/cli.ts";
import { CLOUD, Extras, type ExtSession } from "../apps/cmux-bridge/src/extras.ts";
import { ModelLogins } from "../apps/cmux-bridge/src/model-login.ts";
import { MoveRegistry, toCloud } from "../apps/cmux-bridge/src/moves.ts";
import type { Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { capabilities } from "../server/control/src/features/capabilities.ts";
import { cloudV3, cloudV3Feature } from "../server/control/src/features/cloud-v3.ts";
import { start } from "../server/control/src/main.ts";

const TOKEN = "cloud-v3-bridge-test-token";
const tmpDirs: string[] = [];
const cleanups: Array<() => void> = [];

function mkTmp(): string {
  const dir = mkdtempSync(join(tmpdir(), "cloud-v3-bridge-"));
  tmpDirs.push(dir);
  return dir;
}

afterAll(() => {
  for (const fn of cleanups.splice(0)) fn();
  for (const dir of tmpDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function authHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return { authorization: `Bearer ${TOKEN}`, "content-type": "application/json", ...extra };
}

test("default-off cloud-v3 feature preserves Cloud v2 capabilities and 404s all v3 routes", async () => {
  const dir = mkTmp();
  const app = await start({
    port: 0,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    dataDir: join(dir, "off"),
    features: [capabilities, cloudV3],
    env: {},
  });
  cleanups.push(() => app.stop());

  const caps = (await (await fetch(`${app.url}/v1/capabilities`, { headers: authHeaders() })).json()) as Capabilities;
  expect(caps.runtimes).toEqual({
    default: "machine",
    machine: { enabled: true },
    workspace: { enabled: false, forkModes: [] },
  });
  expect(caps.features["cloud-v3"]).toBeUndefined();

  for (const [method, path, body] of [
    ["POST", "/v1/cloud-v3/home", "{}"],
    ["POST", "/v1/cloud-v3/home/exec", JSON.stringify({ command: "pwd" })],
    ["GET", "/v1/cloud-v3/versions", undefined],
    ["POST", "/v1/cloud-v3/oauth/refresh-singleflight", JSON.stringify({ provider: "claude" })],
    ["POST", "/v1/workspaces/ws_1/prewarm", "{}"],
  ] as const) {
    const res = await fetch(`${app.url}${path}`, {
      method,
      headers: authHeaders(),
      ...(body ? { body } : {}),
    });
    expect(res.status).toBe(404);
    expect(((await res.json()) as { code?: string }).code).toBe("cloud_v3_disabled");
  }
});

test("env-gated cloud-v3 feature flips runtimes.workspace.enabled and serves home, exec, versions, prewarm, and oauth singleflight", async () => {
  const dir = mkTmp();
  let refreshCalls = 0;
  let releaseRefresh!: () => void;
  const prewarmed: string[] = [];

  const feature = cloudV3Feature({
    handlers: {
      exec: (req) => ({
        ok: true,
        workspaceId: req.workspaceId ?? "ws_default",
        exitCode: 0,
        stdout: `ran:${req.command}\n`,
        stderr: "",
      }),
      refreshOAuth: async (req) => {
        refreshCalls += 1;
        await new Promise<void>((r) => {
          releaseRefresh = r;
        });
        return {
          ok: true,
          provider: req.provider,
          accountKey: req.accountKey ?? "default",
          refreshedAt: 1_700_000_000_000,
          expiresAt: 1_700_003_600_000,
          env: { CLAUDE_CODE_OAUTH_TOKEN: "fresh-tok-1" },
        };
      },
      prewarmWorkspace: (workspaceId) => {
        prewarmed.push(workspaceId);
        return { ok: true, workspaceId, state: "ready" };
      },
    },
  });

  const app = await start({
    port: 0,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    dataDir: join(dir, "on"),
    features: [capabilities, feature],
    env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
  });
  cleanups.push(() => app.stop());

  const caps = (await (await fetch(`${app.url}/v1/capabilities`, { headers: authHeaders() })).json()) as Capabilities;
  expect(caps.runtimes).toEqual({
    default: "machine",
    machine: { enabled: true },
    workspace: { enabled: true, forkModes: ["isolated"] },
  });
  expect(caps.features["cloud-v3"]).toBe(true);

  const versions = (await (await fetch(`${app.url}/v1/cloud-v3/versions`, { headers: authHeaders() })).json()) as {
    protocolVersion: string;
    homeReady: boolean;
  };
  expect(versions.protocolVersion).toBe("v3");
  expect(versions.homeReady).toBe(true);

  const h1 = (await (
    await fetch(`${app.url}/v1/cloud-v3/home`, { method: "POST", headers: authHeaders(), body: "{}" })
  ).json()) as { workspaceId: string; created: boolean };
  const h2 = (await (
    await fetch(`${app.url}/v1/cloud-v3/home`, { method: "POST", headers: authHeaders(), body: "{}" })
  ).json()) as { workspaceId: string; created: boolean };
  expect(h1.created).toBe(true);
  expect(h2.created).toBe(false);
  expect(h2.workspaceId).toBe(h1.workspaceId);

  const execRes = (await (
    await fetch(`${app.url}/v1/cloud-v3/home/exec`, {
      method: "POST",
      headers: authHeaders(),
      body: JSON.stringify({ workspaceId: h1.workspaceId, command: "echo hi" }),
    })
  ).json()) as { ok: boolean; workspaceId: string; stdout: string; stderr: string; exitCode: number };
  expect(execRes).toEqual({ ok: true, workspaceId: h1.workspaceId, exitCode: 0, stdout: "ran:echo hi\n", stderr: "" });

  const pw = (await (
    await fetch(`${app.url}/v1/workspaces/${encodeURIComponent(h1.workspaceId)}/prewarm`, {
      method: "POST",
      headers: authHeaders(),
      body: "{}",
    })
  ).json()) as { ok: boolean; workspaceId: string };
  expect(pw.ok).toBe(true);
  expect(prewarmed).toEqual([h1.workspaceId]);

  // Concurrent OAuth refresh requests coalesce into a single backend refresh call.
  const r1 = fetch(`${app.url}/v1/cloud-v3/oauth/refresh-singleflight`, {
    method: "POST",
    headers: authHeaders(),
    body: JSON.stringify({ provider: "claude", accountKey: "acct-1" }),
  }).then((r) => r.json() as Promise<{ coalesced: boolean; env?: Record<string, string> }>);
  const r2 = fetch(`${app.url}/v1/cloud-v3/oauth/refresh-singleflight`, {
    method: "POST",
    headers: authHeaders(),
    body: JSON.stringify({ provider: "claude", accountKey: "acct-1" }),
  }).then((r) => r.json() as Promise<{ coalesced: boolean; env?: Record<string, string> }>);

  await Bun.sleep(10);
  expect(refreshCalls).toBe(1);
  releaseRefresh();
  const [a1, a2] = await Promise.all([r1, r2]);
  expect(refreshCalls).toBe(1);
  expect([a1.coalesced, a2.coalesced].sort()).toEqual([false, true]);
  expect(a1.env?.CLAUDE_CODE_OAUTH_TOKEN).toBe("fresh-tok-1");
  expect(a2.env?.CLAUDE_CODE_OAUTH_TOKEN).toBe("fresh-tok-1");
});

test("cloud-v3 upstream URL mode proxies routes to configured upstream", async () => {
  const dir = mkTmp();
  const seen: Array<{ url: string; method: string; auth: string | null }> = [];
  const feature = cloudV3Feature({
    upstreamUrl: "https://cloud-v3.example.test",
    upstreamToken: "upstream-secret",
    fetch: (async (input, init) => {
      const headers = new Headers(init?.headers);
      seen.push({ url: String(input), method: init?.method ?? "GET", auth: headers.get("authorization") });
      return Response.json({ version: "upstream-v3", protocolVersion: "v3", homeReady: true });
    }) as typeof fetch,
  });

  const app = await start({
    port: 0,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    dataDir: join(dir, "upstream"),
    features: [capabilities, feature],
    env: {},
  });
  cleanups.push(() => app.stop());

  const caps = (await (await fetch(`${app.url}/v1/capabilities`, { headers: authHeaders() })).json()) as Capabilities;
  expect(caps.runtimes?.workspace.enabled).toBe(true);

  const res = (await (await fetch(`${app.url}/v1/cloud-v3/versions`, { headers: authHeaders() })).json()) as {
    version: string;
  };
  expect(res.version).toBe("upstream-v3");
  expect(seen).toEqual([
    { url: "https://cloud-v3.example.test/v1/cloud-v3/versions", method: "GET", auth: "Bearer upstream-secret" },
  ]);
});

test("Bridge creates workspace-bound thread with --workspace terminalArgv when runtimes.workspace.enabled is true", async () => {
  const dir = mkTmp();
  const app = await start({
    port: 0,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    dataDir: join(dir, "bridge-v3"),
    features: [capabilities, cloudV3Feature({ enabled: true })],
    env: {},
  });
  cleanups.push(() => app.stop());

  const notifications: Array<{ method: string; params: Json }> = [];
  const peer = {
    notify(method: string, params: Json) {
      notifications.push({ method, params });
    },
    async request<T = Json>() {
      return {} as T;
    },
  } as unknown as RpcPeer;

  const bridge = new Bridge(peer, {
    baseUrl: app.url,
    token: TOKEN,
    agent: "echo",
    size: "sm",
    statePath: join(dir, "sessions.json"),
    terminalCommand: "cmux-cloud-v2 term",
    terminalArgv: ["cmux-cloud-v2", "term"],
    env: { CMUX_CLOUD_V2_AUTO: "off" },
    modelLogin: async () => undefined,
  });
  cleanups.push(() => bridge.close());

  const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
  // Trigger first prompt (creates workspace thread without allocating any machine).
  const promptPromise = peer.onRequest!("session/prompt", {
    sessionId: created.sessionId,
    prompt: [{ type: "text", text: "hello cloud v3" }],
  });
  // Wait briefly for thread creation + announce, then cancel the pending turn cleanly.
  let announcedCloud: Record<string, unknown> | undefined;
  for (let i = 0; i < 40; i++) {
    for (const n of notifications) {
      const meta = (n.params as { update?: { _meta?: Record<string, unknown> } }).update?._meta?.["cmux.cloud"] as
        | Record<string, unknown>
        | undefined;
      if (meta?.threadId && meta?.workspaceId) {
        announcedCloud = meta;
        break;
      }
    }
    if (announcedCloud) break;
    await Bun.sleep(25);
  }
  expect(announcedCloud).toBeDefined();
  expect(announcedCloud!.machineId).toBeNull();
  expect(typeof announcedCloud!.workspaceId).toBe("string");
  expect(announcedCloud!.terminalArgv).toEqual([
    "cmux-cloud-v2",
    "term",
    "--thread",
    announcedCloud!.threadId,
    "--workspace",
    announcedCloud!.workspaceId,
  ]);
  expect(announcedCloud!.terminal).toBe(
    `cmux-cloud-v2 term --thread ${announcedCloud!.threadId} --workspace ${announcedCloud!.workspaceId}`,
  );
  // Zero machines allocated for the workspace-bound thread.
  expect(app.control.machines.size).toBe(0);

  peer.onNotify?.("session/cancel", { sessionId: created.sessionId });
  await Promise.race([promptPromise, Bun.sleep(200)]);
});

test("Extras cloud_prewarm routes to /v1/workspaces/:id/prewarm when enabled and keeps /v1/prewarm when off", async () => {
  for (const workspaceEnabled of [false, true] as const) {
    const dir = mkTmp();
    const calls: Array<{ method: string; path: string; body?: unknown }> = [];
    const fakeClient = {
      async call<T>(method: string, path: string, body?: unknown): Promise<T> {
        calls.push({ method, path, body });
        if (path === "/v1/capabilities") {
          return {
            features: { prewarm: true },
            runtimes: {
              default: "machine",
              machine: { enabled: true },
              workspace: { enabled: workspaceEnabled, forkModes: workspaceEnabled ? ["isolated"] : [] },
            },
          } as T;
        }
        if (path === "/v1/cloud-v3/home") {
          return { workspaceId: "ws_home_prewarm", status: "ready", created: true } as T;
        }
        return { ok: true, state: "ready" } as T;
      },
    } as unknown as CloudClient;

    const cloudV3Bridge = new CloudV3Bridge(fakeClient);
    const store = new SessionStore(join(dir, "sessions.json"));
    const extras = new Extras(
      {
        client: fakeClient,
        store,
        statePath: join(dir, "sessions.json"),
        size: "sm",
        log: () => {},
        persist: () => {},
        busy: () => false,
        bind: async () => {},
        cloudV3: cloudV3Bridge,
      },
      { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V3_PREWARM_DEBOUNCE_MS: "0" },
    );

    const session: ExtSession = {
      id: "cv2_test",
      agent: "claude",
      model: "claude/default",
      effort: "high",
      mode: "default",
      size: "sm",
      createdAt: Date.now(),
      lastSeq: 0,
    };

    await extras.setOption(session, CLOUD.prewarm, "sm:claude");
    extras.close();

    if (workspaceEnabled) {
      expect(calls.some((c) => c.path === "/v1/cloud-v3/home")).toBe(true);
      expect(calls.some((c) => c.path === "/v1/workspaces/ws_home_prewarm/prewarm")).toBe(true);
      expect(calls.some((c) => c.path === "/v1/prewarm")).toBe(false);
    } else {
      expect(calls.some((c) => c.path === "/v1/prewarm")).toBe(true);
      expect(calls.some((c) => c.path.includes("/v1/workspaces/"))).toBe(false);
    }
  }
});

test("cli resolveBridgeTermTarget handles workspace-bound threads (machineId: null) and preserves machine threads", () => {
  const wsThread: Pick<ThreadInfo, "id" | "machineId" | "runtime"> = {
    id: "thr_ws_1",
    machineId: null,
    runtime: { kind: "workspace", workspaceId: "ws_home_abc", generation: 1 },
  };
  expect(resolveBridgeTermTarget({ thread: wsThread, workspaceRuntimeEnabled: true })).toEqual({
    kind: "workspace",
    workspaceId: "ws_home_abc",
    threadId: "thr_ws_1",
  });
  expect(
    resolveBridgeTermTarget({ thread: wsThread, workspaceId: "ws_override", workspaceRuntimeEnabled: true }),
  ).toEqual({
    kind: "workspace",
    workspaceId: "ws_override",
    threadId: "thr_ws_1",
  });

  // Legacy machine-bound thread remains untouched.
  const machineThread: Pick<ThreadInfo, "id" | "machineId" | "runtime"> = {
    id: "thr_m_1",
    machineId: "m_42",
  };
  expect(resolveBridgeTermTarget({ thread: machineThread, workspaceRuntimeEnabled: false })).toEqual({
    kind: "machine",
    machineId: "m_42",
    threadId: "thr_m_1",
  });

  // Missing machineId with no workspace runtime still throws.
  expect(() =>
    resolveBridgeTermTarget({
      thread: { id: "thr_none", machineId: null },
      workspaceRuntimeEnabled: false,
    }),
  ).toThrow(/name a machine or workspace/);
});

test("toCloud checks /v1/cloud-v3/versions, ensures /v1/cloud-v3/home, and creates a zero-machine workspace thread when enabled", async () => {
  const dir = mkTmp();
  const app = await start({
    port: 0,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    dataDir: join(dir, "move-v3"),
    features: [capabilities, cloudV3Feature({ enabled: true })],
    env: {},
  });
  cleanups.push(() => app.stop());

  const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
  const cloudV3Bridge = new CloudV3Bridge(client);
  const registry = new MoveRegistry(join(dir, "moves.json"));
  let stopped = 0;
  let resumed = 0;

  const res = await toCloud(
    {
      client,
      registry,
      cloudV3: cloudV3Bridge,
      hostId: "test-mac",
      local: {
        async get() {
          return {
            sessionId: "local_1",
            harness: "echo",
            agent: "echo",
            agentSessionId: "sess_local_1",
            cwd: dir,
            title: "Move me",
            working: false,
          };
        },
        async stop() {
          stopped += 1;
        },
        async resume() {
          resumed += 1;
        },
        async open() {
          return "shown_1";
        },
        close() {},
      },
    },
    "local_1",
  );

  expect(stopped).toBe(1);
  expect(resumed).toBe(0);
  expect(res.thread.machineId).toBeNull();
  expect(res.thread.runtime?.kind).toBe("workspace");
  expect(res.entry.workspaceId).toBe(
    res.thread.runtime?.kind === "workspace" ? res.thread.runtime.workspaceId : undefined,
  );
  expect(res.entry.place).toBe("cloud");
  expect(app.control.machines.size).toBe(0);
});

test("ModelLogins.refresh coordinates expiring OAuth tokens through singleflight when enabled and falls back when off", async () => {
  const delivered: Array<{ threadId: string; env: Record<string, string> }> = [];
  let singleflightCalls = 0;
  let sourceReads = 0;

  const logins = new ModelLogins({
    source: async () => {
      sourceReads += 1;
      return {
        env: { CLAUDE_CODE_OAUTH_TOKEN: `source-tok-${sourceReads}` },
        expiresAt: Date.now() + 120_000,
        connection: "claude-oauth",
      };
    },
    put: async (threadId, credentials) => {
      delivered.push({ threadId, env: credentials.env });
    },
    baseUrl: "http://127.0.0.1:4780",
    refreshSingleflight: async (req) => {
      singleflightCalls += 1;
      expect(req.agent).toBe("claude");
      expect(req.threadId).toBe("thr_oauth_1");
      expect(req.connection).toBe("claude-oauth");
      return {
        env: { CLAUDE_CODE_OAUTH_TOKEN: "singleflight-fresh-tok" },
        expiresAt: Date.now() + 3_600_000,
        connection: req.connection,
      };
    },
  });

  const startCreds = await logins.forStart("chat_1", "claude", "claude-sonnet-4");
  expect(startCreds?.env.CLAUDE_CODE_OAUTH_TOKEN).toBe("source-tok-1");
  logins.started("chat_1", "thr_oauth_1");

  expect(await logins.refresh("chat_1")).toBe(true);
  expect(singleflightCalls).toBe(1);
  expect(sourceReads).toBe(1);
  expect(delivered).toEqual([
    { threadId: "thr_oauth_1", env: { CLAUDE_CODE_OAUTH_TOKEN: "singleflight-fresh-tok" } },
  ]);
  logins.close();

  // Default-off (no refreshSingleflight): uses ordinary source read + deliver.
  const fallbackDelivered: Array<{ threadId: string; env: Record<string, string> }> = [];
  let fallbackReads = 0;
  const offLogins = new ModelLogins({
    source: async () => {
      fallbackReads += 1;
      return { env: { CLAUDE_CODE_OAUTH_TOKEN: `off-tok-${fallbackReads}` }, expiresAt: Date.now() + 120_000 };
    },
    put: async (threadId, credentials) => {
      fallbackDelivered.push({ threadId, env: credentials.env });
    },
    baseUrl: "http://127.0.0.1:4780",
  });
  await offLogins.forStart("chat_2", "claude");
  offLogins.started("chat_2", "thr_oauth_2");
  expect(await offLogins.refresh("chat_2")).toBe(true);
  expect(fallbackReads).toBe(2);
  expect(fallbackDelivered).toEqual([
    { threadId: "thr_oauth_2", env: { CLAUDE_CODE_OAUTH_TOKEN: "off-tok-2" } },
  ]);
  offLogins.close();
});

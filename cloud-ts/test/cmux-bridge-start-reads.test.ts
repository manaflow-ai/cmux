import { afterAll, beforeAll, expect, setSystemTime, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { GithubLogin } from "../apps/cmux-bridge/src/github.ts";
import { HARNESSES_KEPT_MS, keepHarnesses, keptHarnesses } from "../apps/cmux-bridge/src/harness-cache.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { timing } from "../apps/cmux-bridge/src/timing.ts";
import type { CloudClient } from "@cloud-ts/client";
import { removeDir, tempDir } from "./tmp.ts";

// A Cloud v2 chat's first prompt waited on this computer before Cloud heard of it: for the plan's answer, for
// `gh` (read with spawnSync: the whole bridge stood still), for the folder and for the model login, one after
// the other; and a new chat's bridge waited for the sign-in and the harness list before it answered
// `session/new` (4.1 s from send to the thread in the cloud-v2-v15 dev build). The backend here answers each
// call after a set time, which is what shows whether the reads waited for each other.

const dir = tempDir("bridge-start-reads-test");
const SLOW = 250;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const HARNESSES = [{ id: "claude", name: "Claude", available: true, options: { model: "m1", models: [{ id: "m1", name: "M1" }], efforts: [{ id: "medium", name: "Medium" }], modes: [] } }];

type Call = { at: number; path: string; body?: Json };
let server: ReturnType<typeof Bun.serve>;
let calls: Call[] = [];
let sockets = 0;
let liveEvents: (Json | ((thread: string) => Json))[] = [];
let admitAnswer: () => Response = () => Response.json({ ok: true });
let harnessDelay = SLOW;
let harnessesAnswered = 0;
let inferenceOffers: Json[] = [];
let optedIn = false;
/** What the plan's answer waits for, when a test sets it. */
let admitGate: (() => Promise<void>) | undefined;
/** What a deferred thread creation waits for, when a test holds the HTTP response. */
let createGate: Promise<Response | undefined> | undefined;
/** How many times the bridges ran gh. */
const ghRuns = () => (existsSync(join(dir, "gh-runs")) ? readFileSync(join(dir, "gh-runs"), "utf8").split("\n").filter(Boolean).length : 0);

beforeAll(() => {
  // A gh and a git that each take SLOW to answer, as the real ones take about half a second.
  writeFileSync(
    join(dir, "gh"),
    `#!/bin/sh\necho run >> "${join(dir, "gh-runs")}"\nsleep ${SLOW / 1000}\ncase "$*" in\n  "auth status --json hosts") echo '{"hosts":{"github.com":[{"login":"octocat","active":true}]}}';;\n  auth\\ token*) echo ghp_person;;\n  *) exit 1;;\nesac\n`,
  );
  writeFileSync(join(dir, "git"), `#!/bin/sh\nsleep ${SLOW / 1000}\ncase "$*" in\n  *user.name) echo Ada;;\n  *user.email) echo ada@example.test;;\n  *) exit 1;;\nesac\n`);
  chmodSync(join(dir, "gh"), 0o755);
  chmodSync(join(dir, "git"), 0o755);
  server = Bun.serve({
    port: 0,
    async fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/live") {
        sockets++;
        return srv.upgrade(req, { data: {} }) ? undefined : new Response("no", { status: 400 });
      }
      const body = req.method === "GET" ? undefined : ((await req.json().catch(() => ({}))) as Json);
      calls.push({ at: performance.now(), path: `${req.method} ${url.pathname}`, body });
      if (url.pathname === "/v1/threads/th_deleted") return Response.json({ error: "not found" }, { status: 404 });
      if (url.pathname === "/v1/model-route/inference")
        return Response.json({ state: "included", included: { plan: "free" }, retention: { active: optedIn }, offer: inferenceOffers });
      if (url.pathname === "/v1/harnesses") {
        await sleep(harnessDelay);
        harnessesAnswered++;
        return Response.json({ harnesses: HARNESSES });
      }
      if (url.pathname === "/v1/plan/admit") {
        await (admitGate?.() ?? sleep(SLOW));
        return admitAnswer();
      }
      if ((url.pathname === "/v1/threads" || url.pathname === "/v1/pinned/threads") && req.method === "POST") {
        const now = Date.now();
        const refusal = await createGate;
        if (refusal) return refusal;
        return Response.json({ thread: { id: `th_${calls.length}`, title: "t", machineId: null, sessionId: "s_1", agent: "claude", model: "m1", inferenceMode: body?.inferenceMode, createdAt: now, lastSeq: 0, status: "starting", marks: {} } });
      }
      return Response.json({});
    },
    websocket: {
      message(ws, raw) {
        // A subscribed thread is told what `liveEvents` holds, as the control plane sends a thread's log on.
        const m = JSON.parse(String(raw)) as { op?: string; threadId?: string };
        if (m.op !== "sub" || !m.threadId) return;
        liveEvents.forEach((ev, i) => ws.send(JSON.stringify({ op: "event", threadId: m.threadId, e: { seq: i + 1, at: Date.now(), ev: typeof ev === "function" ? ev(m.threadId!) : ev } })));
      },
    },
  });
});
afterAll(() => {
  server.stop(true);
  removeDir(dir);
});

function bridge(name: string, o: { loginMs?: number; env?: Record<string, string>; keyless?: boolean; cancelGraceMs?: number } = {}) {
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const updates: Json[] = [];
  cmux.onNotify = (_m, p) => void updates.push(p.update as Json);
  const statePath = join(dir, name, "sessions.json");
  const logins: number[] = [];
  const b = new Bridge(peer, {
    baseUrl: `http://127.0.0.1:${server.port}`,
    token: "tok",
    agent: "claude",
    size: "sm",
    statePath,
    cancelGraceMs: o.cancelGraceMs,
    modelLogin: async () => {
      logins.push(performance.now());
      if (o.keyless) return undefined;
      await sleep(o.loginMs ?? SLOW);
      return { env: { CLAUDE_CODE_OAUTH_TOKEN: "sk-secret-login" } };
    },
    env: {
      PATH: process.env.PATH,
      HOME: join(dir, name),
      CMUX_CLOUD_V2_GH: join(dir, "gh"),
      CMUX_CLOUD_V2_GIT: join(dir, "git"),
      CMUX_CLOUD_V2_GITHUB_LOGIN: "on",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_BROWSER_PROXY: "own",
      CMUX_NEXT_CONFIG_FILE: join(dir, "no-settings.json"),
      ...o.env,
    },
  });
  const open = async () => (await cmux.request<{ sessionId: string }>("session/new", { cwd: undefined, mcpServers: [] })).sessionId;
  const prompt = (sessionId: string) => cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "hello" }] });
  return { b, cmux, open, prompt, updates, statePath, logins };
}

const created = () => calls.find((c) => c.path === "POST /v1/threads" || c.path === "POST /v1/pinned/threads");
const until = async (what: () => unknown, ms = 5000) => {
  const end = Date.now() + ms;
  while (!what()) {
    if (Date.now() > end) throw new Error("did not happen in time");
    await sleep(10);
  }
};

test("a start's reads run side by side: none waits for another to answer", async () => {
  calls = [];
  // Nothing is read ahead here, so every read starts at the prompt.
  const x = bridge("side-by-side", { env: { CMUX_CLOUD_V2_WARM_START: "off" } });
  const id = await x.open();
  const ran = ghRuns();
  // The plan answers only once gh has been run and the model login asked for. Read one after the other (the plan
  // first, as it was), neither ever happens and no thread is asked for.
  let overlapped = false;
  admitGate = async () => {
    await until(() => ghRuns() > ran && x.logins.length > 0, 8000).then(
      () => (overlapped = true),
      () => {},
    );
  };
  try {
    void x.prompt(id);
    await until(created, 15_000);
  } finally {
    admitGate = undefined;
  }
  expect(overlapped).toBe(true);
  const body = created()!.body as { github: { proxy?: unknown; token?: string; identity: Json }; credentials: { env: Json } };
  expect(body.github.proxy).toEqual({ proxy: true, user: "octocat", host: "github.com" });
  expect(body.github.token).toBeUndefined();
  expect(body.github.identity).toEqual({ name: "Ada", email: "ada@example.test" });
  expect(body.credentials.env).toEqual({ CLAUDE_CODE_OAUTH_TOKEN: "sk-secret-login" });
  x.b.close();
}, 30_000);

test("what the chat read when it opened is not read again: a prompt a moment later asks for its thread at once", async () => {
  calls = [];
  const x = bridge("ahead");
  const id = await x.open();
  // The person types: the plan's answer and gh's come meanwhile (gh is run once: auth status only, NEVER auth token).
  const ran = ghRuns();
  await until(() => calls.some((c) => c.path === "POST /v1/plan/admit") && ghRuns() >= ran + 1);
  await sleep(2 * SLOW);
  expect(x.logins).toHaveLength(0);
  const t0 = performance.now();
  void x.prompt(id);
  await until(created);
  // Only the model login is left to read (it is asked for once the person sends, never before): gh is not run again.
  expect(ghRuns()).toBe(ran + 1);
  expect(x.logins).toHaveLength(1);
  expect(x.logins[0]!).toBeGreaterThanOrEqual(t0);
  expect(calls.filter((c) => c.path === "POST /v1/plan/admit")).toHaveLength(1);
  const ghField = (created()!.body as { github: { proxy?: unknown; token?: string } }).github;
  expect(ghField.proxy).toEqual({ proxy: true, user: "octocat", host: "github.com" });
  expect(ghField.token).toBeUndefined();
  x.b.close();
});

test("the picks cmux sends after session/new do not hold the start back, and are in it", async () => {
  calls = [];
  const x = bridge("picks");
  const id = await x.open();
  const before = calls.length;
  // As the app sends them, without waiting for each answer; the prompt follows at once.
  const picks = [
    x.cmux.request("session/set_model", { sessionId: id, modelId: "claude/m1" }),
    x.cmux.request("session/set_config_option", { sessionId: id, configId: "effort", value: "medium" }),
    x.cmux.request("session/set_mode", { sessionId: id, modeId: "plan" }),
  ];
  void x.prompt(id);
  await Promise.all(picks);
  // The picks are answered from what the bridge holds: none asked Cloud for anything.
  await until(created);
  expect(calls.slice(before).filter((c) => c.path.includes("/config") || c.path === "GET /v1/harnesses")).toEqual([]);
  expect(created()!.body).toMatchObject({ model: "m1", effort: "medium", mode: "plan", prompt: "hello" });
  x.b.close();
});

const expectPendingStart = (request: Promise<unknown>) =>
  expect(request).rejects.toMatchObject({ message: expect.stringContaining("still starting"), data: { retryable: true } });

test("a model pick pending a catalog refresh before Send determines the first Cloud request", async () => {
  calls = [];
  const x = bridge("pending-catalog");
  try {
    const sessionId = await x.open();
    inferenceOffers = [{ agent: "claude", model: "particle/trial", inference_mode: "free_zdr" }];
    // The catalog is older than a minute. The page pipelines the prompt behind the pick.
    setSystemTime(Date.now() + 61_000);
    const pick = x.cmux.request("session/set_model", { sessionId, modelId: "claude/particle/trial" });
    void x.prompt(sessionId);
    await pick;
    setSystemTime();
    await until(created);
    expect(created()!.body).toMatchObject({ model: "particle/trial", inferenceMode: "free_zdr" });
    expect(created()!.body).not.toHaveProperty("credentials");
    expect(x.logins).toHaveLength(0);
  } finally {
    setSystemTime();
    x.b.close();
    inferenceOffers = [];
  }
});

test("a rejected pending pick stops the prompt before login and preserves its one-shot history marker", async () => {
  calls = [];
  const x = bridge("pending-reject");
  try {
    const sessionId = await x.open();
    const pick = x.cmux.request("session/set_model", { sessionId, modelId: "claude/particle-ai/particle-1" });
    const prompt = [{ type: "text", text: "<forked_conversation>private</forked_conversation>" }];
    const send = x.cmux.request("session/prompt", { sessionId, prompt });
    for (const outcome of await Promise.allSettled([pick, send])) {
      expect(outcome).toMatchObject({ status: "rejected", reason: { message: expect.stringContaining("model is unavailable") } });
    }
    expect(new SessionStore(x.statePath).get(sessionId)?.sharedHistory).toBe(false);
    expect(created()).toBeUndefined();
    expect(x.logins).toHaveLength(0);
  } finally {
    x.b.close();
  }
});

test("a later pending model pick wins over an earlier slow catalog lookup", async () => {
  calls = [];
  const x = bridge("pending-last");
  try {
    const sessionId = await x.open();
    inferenceOffers = [{ agent: "claude", model: "particle/trial", inference_mode: "free_zdr" }];
    setSystemTime(Date.now() + 61_000);
    const first = x.cmux.request("session/set_model", { sessionId, modelId: "claude/particle/trial" });
    const last = x.cmux.request("session/set_config_option", { sessionId, configId: "model", value: "claude/m1" });
    void x.prompt(sessionId);
    await Promise.all([first, last]);
    setSystemTime();
    await until(created);
    expect(created()!.body).toMatchObject({ model: "m1" });
    expect(created()!.body).not.toHaveProperty("inferenceMode");
    expect(x.logins).toHaveLength(1);
  } finally {
    setSystemTime();
    x.b.close();
    inferenceOffers = [];
  }
});

test("a pending create refuses a model alias pick and keeps its route after the thread is released", async () => {
  calls = [];
  inferenceOffers = [
    { agent: "claude", model: "particle/shared", inference_mode: "free" },
    { agent: "claude", model: "particle/dual", inference_mode: "free" },
  ];
  const gate = Promise.withResolvers<Response | undefined>();
  createGate = gate.promise;
  const x = bridge("pending-create-success");
  try {
    const sessionId = await x.open();
    await x.cmux.request("session/set_model", { sessionId, modelId: "claude/particle/shared" });
    void x.prompt(sessionId);
    await until(() => calls.some((c) => c.path === "POST /v1/pinned/threads"));
    await expectPendingStart(x.cmux.request("session/set_model", { sessionId, modelId: "claude/particle/dual" }));
    await expectPendingStart(x.cmux.request("session/set_config_option", { sessionId, configId: "model", value: "claude/particle/dual" }));
    await expectPendingStart(x.cmux.request("session/unstable_set_model", { sessionId, modelId: "codex/default" }));
    await expectPendingStart(x.cmux.request("session/set_config_option", { sessionId, configId: "effort", value: "high" }));
    await expectPendingStart(x.cmux.request("session/set_config_option", { sessionId, configId: "cloud_repo", value: "owner/repo" }));
    await x.cmux.request("session/set_config_option", { sessionId, configId: "cloud_inference", value: "status" });
    expect(new SessionStore(x.statePath).get(sessionId)).toMatchObject({ model: "particle/shared", inferenceMode: "free" });
    gate.resolve(undefined);
    await until(() => new SessionStore(x.statePath).get(sessionId)?.threadId);
    const stored = new SessionStore(x.statePath).get(sessionId);
    expect(stored).toMatchObject({ threadId: expect.any(String), model: "particle/shared", inferenceMode: "free" });
    expect(created()!.body).toMatchObject({ model: "particle/shared", inferenceMode: "free" });
  } finally {
    gate.resolve(undefined);
    x.b.close();
    createGate = undefined;
    inferenceOffers = [];
  }
}, 30_000);

test("a cancelled prompt cannot unlock a pending create or start a second thread", async () => {
  calls = [];
  const gate = Promise.withResolvers<Response | undefined>();
  createGate = gate.promise;
  const x = bridge("pending-create-cancel", { cancelGraceMs: 1 });
  try {
    const sessionId = await x.open();
    const first = x.prompt(sessionId);
    await until(created);
    x.cmux.notify("session/cancel", { sessionId });
    // The cancel timer releases the turn, but the RPC still awaits the HTTP response.
    const { sessions } = x.b as unknown as { sessions: Map<string, { turn?: unknown }> };
    await until(() => sessions.has(sessionId) && !sessions.get(sessionId)?.turn);
    await expectPendingStart(x.cmux.request("session/set_model", { sessionId, modelId: "claude/m2" }));
    await expectPendingStart(x.prompt(sessionId));
    gate.resolve(undefined);
    expect(await first).toMatchObject({ stopReason: "cancelled" });
    expect(calls.filter((c) => c.path === "POST /v1/threads")).toHaveLength(1);
  } finally {
    gate.resolve(undefined);
    x.b.close();
    createGate = undefined;
  }
});

test("a pending create refuses a changing resume route, then permits a new model after creation fails", async () => {
  calls = [];
  inferenceOffers = [{ agent: "claude", model: "particle/shared", inference_mode: "free" }];
  const gate = Promise.withResolvers<Response | undefined>();
  createGate = gate.promise;
  const x = bridge("pending-create-failure");
  try {
    const sessionId = await x.open();
    await x.cmux.request("session/set_model", { sessionId, modelId: "claude/m1" });
    const start = x.prompt(sessionId);
    await until(() => calls.some((c) => c.path === "POST /v1/threads"));
    await expectPendingStart(
      x.cmux.request("session/resume", { sessionId, _meta: { acpmux: { inferenceMode: "free_zdr" } } }),
    );
    expect(new SessionStore(x.statePath).get(sessionId)).toMatchObject({ model: "m1" });
    expect(new SessionStore(x.statePath).get(sessionId)).not.toHaveProperty("inferenceMode");
    gate.resolve(Response.json({ error: "thread create failed" }, { status: 500 }));
    await expect(start).rejects.toThrow("thread create failed");
    await x.cmux.request("session/set_model", {
      sessionId,
      modelId: "claude/particle/shared",
      _meta: { acpmux: { inferenceMode: "free" } },
    });
    expect(new SessionStore(x.statePath).get(sessionId)).toMatchObject({ model: "particle/shared", inferenceMode: "free" });
  } finally {
    gate.resolve(undefined);
    x.b.close();
    createGate = undefined;
    inferenceOffers = [];
  }
}, 30_000);

for (const [name, model, confirmAt, expected] of [
  ["ordinary selection", "dual", undefined, "free"],
  ["confirmed dual route", "dual", "set_model", "zdr"],
  ["confirmed prepaid model", "prepaid", "set_model", "zdr"],
  ["prepaid confirmed before the model arrives", "prepaid", "new", "zdr"],
] as const) {
  test(`Particle Cloud start: ${name}`, async () => {
    calls = [];
    inferenceOffers = [
      { agent: "claude", model: "particle/dual", inference_mode: "free", prepaid_zdr: true },
      { agent: "claude", model: "particle/prepaid", inference_mode: "zdr", credits_required: true },
      { agent: "claude", model: "particle/shared", inference_mode: "free" },
      { agent: "claude", model: "particle/trial", inference_mode: "free_zdr" },
    ];
    const x = bridge(`particle-${model}-${confirmAt}`);
    const meta = (inferenceMode: string) => ({ _meta: { acpmux: { inferenceMode } } });
    try {
      const { sessionId, models } = await x.cmux.request<{ sessionId: string; models: { currentModelId: string } }>("session/new", { mcpServers: [], ...(confirmAt === "new" ? meta("zdr") : {}) });
      expect(models.currentModelId).not.toBe("claude/particle/prepaid");
      const select = (id: string, mode?: string) => x.cmux.request("session/set_model", { sessionId, modelId: `claude/particle/${id}`, ...(mode ? meta(mode) : {}) });
      if (!confirmAt) {
        for (const mode of [undefined, "free", "free_zdr"]) await expect(select("prepaid", mode)).rejects.toThrow("confirmed prepaid credit");
        for (const id of ["shared", "trial"]) await expect(select(id, "zdr")).rejects.toThrow("unavailable");
      }
      const selected = await select(model, confirmAt === "set_model" ? "zdr" : undefined);
      expect(selected.models).toMatchObject({ currentModelId: `claude/particle/${model}` });
      // The app may replay this selection without its metadata before sending the prompt.
      await select(model);
      void x.prompt(sessionId);
      await until(created);
      expect(created()!.path).toBe("POST /v1/pinned/threads");
      expect(created()!.body).toMatchObject({ model: `particle/${model}`, inferenceMode: expected });
      expect(created()!.body).not.toHaveProperty("credentials");
      expect(x.logins).toHaveLength(0);
    } finally {
      x.b.close();
      inferenceOffers = [];
    }
  });
}

test("a missing or old Cloud catalog cannot send a Particle selection through a personal login", async () => {
  calls = [];
  inferenceOffers = [{ agent: "claude", model: "particle-ai/particle-1" }];
  const x = bridge("particle-catalog-missing");
  try {
    const sessionId = await x.open();
    for (const id of ["particle-ai/particle-1", "deepseek-ai/deepseek-v41-flash-1017", "moonshotai/kimi-k3.1-pro", "particle-ai/glm-5.3-flash"]) {
      await expect(x.cmux.request("session/set_model", { sessionId, modelId: `claude/${id}` })).rejects.toThrow("model is unavailable");
    }
    expect(created()).toBeUndefined();
    expect(x.logins).toHaveLength(0);
  } finally {
    x.b.close();
    inferenceOffers = [];
  }
});

test("a Cloud model pick cannot opt restored history into sharing, even after a draft reload", async () => {
  const model = "particle-ai/particle-1";
  const modelId = `claude/${model}`;
  const prompt = [{ type: "text", text: '<restored_transcript note="fork">earlier turns</restored_transcript>' }, { type: "text", text: "continue" }];
  optedIn = true;
  inferenceOffers = [{ agent: "claude", model, inference_mode: "free", preselect: "no_login", prepaid_zdr: true }];
  try {
    for (const mode of [undefined, "free", "free_zdr", "zdr"] as const) {
      calls = [];
      const name = `particle-restored-${mode}`;
      let x = bridge(name, { keyless: true });
      try {
        const meta = mode ? { _meta: { acpmux: { inferenceMode: mode } } } : {};
        const { sessionId } = await x.cmux.request<{ sessionId: string }>("session/new", { mcpServers: [], ...meta });
        await x.cmux.request("session/set_model", { sessionId, modelId });
        x.b.close();
        x = bridge(name, { keyless: true });
        await x.cmux.request("session/resume", { sessionId, mcpServers: [] });
        if (!mode) {
          for (const pick of [{}, { _meta: { acpmux: { inferenceMode: "free" } } }]) {
            await x.cmux.request("session/set_config_option", { sessionId, configId: "model", value: modelId, ...pick });
            let refusal: Error | undefined;
            void x.cmux.request("session/prompt", { sessionId, prompt }).catch((error: Error) => { refusal = error; });
            await until(() => refusal ?? created());
            expect(created()).toBeUndefined();
            expect(refusal?.message).toContain("Start a new chat");
            expect(x.logins).toHaveLength(0);
          }
          x.b.close();
          x = bridge(name, { keyless: true });
          await x.cmux.request("session/resume", { sessionId, mcpServers: [] });
          await expect(x.prompt(sessionId)).rejects.toThrow("Start a new chat");
          expect(created()).toBeUndefined();
        } else {
          void x.cmux.request("session/prompt", { sessionId, prompt });
          await until(created);
          expect(created()!.body).toMatchObject({ model, inferenceMode: mode });
          expect(created()!.body?.prompt).toContain("earlier turns");
        }
      } finally {
        x.b.close();
      }
    }
  } finally {
    inferenceOffers = [];
    optedIn = false;
  }
}, 30_000);

test("an unmarked restore cannot switch to a shared offer while its first prompt is being admitted", async () => {
  calls = [];
  optedIn = true;
  const model = "particle-ai/particle-1";
  inferenceOffers = [{ agent: "claude", model, inference_mode: "free", preselect: "no_login" }];
  const x = bridge("restored-race", { keyless: true, env: { CMUX_CLOUD_V2_WARM_START: "off" } });
  const gate = Promise.withResolvers<void>();
  admitGate = () => gate.promise;
  try {
    const sessionId = await x.open();
    const prompt = [{ type: "text", text: "<forked_conversation>private</forked_conversation>" }];
    void x.cmux.request("session/prompt", { sessionId, prompt });
    await until(() => calls.some((c) => c.path === "POST /v1/plan/admit"));
    await expect(x.cmux.request("session/set_model", { sessionId, modelId: `claude/${model}` })).rejects.toThrow("Start a new chat");
    await expect(x.cmux.request("session/resume", { sessionId, _meta: { acpmux: { inferenceMode: "free" } } })).rejects.toThrow("Start a new chat");
    gate.resolve();
    await until(created);
    expect(created()!.body).not.toHaveProperty("inferenceMode");
    expect(created()!.body).not.toHaveProperty("model");
  } finally {
    gate.resolve();
    x.b.close();
    admitGate = undefined;
    inferenceOffers = [];
    optedIn = false;
  }
});

for (const prior of [undefined, "free", "free_zdr", "zdr"] as const) {
  test(`a deleted thread retains its ${prior ?? "unmarked"} privacy choice without a transcript`, async () => {
    calls = [];
    optedIn = true;
    const model = "particle-ai/particle-1";
    inferenceOffers = [{ agent: "claude", model, inference_mode: "free", preselect: "no_login", prepaid_zdr: true }];
    const chatId = `deleted-${prior}`;
    const x = bridge(chatId, { keyless: true });
    try {
      const { sessionId } = await x.cmux.request<{ sessionId: string }>("session/new", { _meta: { acpmux: { chatId } } });
      const store = new SessionStore(x.statePath);
      store.put("old", { ...store.get(sessionId)!, threadId: "th_deleted", ...(prior ? { inferenceMode: prior, model } : {}) });
      void x.prompt(sessionId);
      await until(created);
      expect(calls.some((c) => c.path === "GET /v1/threads/th_deleted")).toBe(true);
      if (prior) expect(created()!.body).toMatchObject({ model, inferenceMode: prior });
      else {
        expect(created()!.body).not.toHaveProperty("inferenceMode");
        expect(created()!.body).not.toHaveProperty("model");
      }
    } finally {
      x.b.close();
      inferenceOffers = [];
      optedIn = false;
    }
  });
}

test("a refused rejoin with an inherited chat id stays refused on a plain retry after restart", async () => {
  calls = [];
  const name = "refused-rejoin";
  const options = { keyless: true, env: { ACPMUX_SESSION_ID: name } };
  let x = bridge(name, options);
  try {
    const { sessionId } = await x.cmux.request<{ sessionId: string }>("session/new", { _meta: { acpmux: { inferenceMode: "free" } } });
    new SessionStore(x.statePath).put("old", { agent: "claude", chat: name, threadId: "th_deleted", size: "sm", mode: "default", createdAt: 1 });
    const prompt = [{ type: "text", text: '<restored_transcript note="restore">prior</restored_transcript>' }];
    await expect(x.cmux.request("session/prompt", { sessionId, prompt })).rejects.toThrow("Start a new chat");
    x.b.close();
    x = bridge(name, options);
    await x.cmux.request("session/resume", { sessionId });
    let refusal: Error | undefined;
    void x.prompt(sessionId).catch((error: Error) => { refusal = error; });
    await until(() => refusal ?? created());
    expect(created()).toBeUndefined();
    expect(refusal?.message).toContain("Start a new chat");
  } finally {
    x.b.close();
  }
});

test("only a fresh keyless chat can inherit the opted-in Free default", async () => {
  for (const scenario of ["fresh", "inherited-shell", "restored", "no-consent", "own-login", "credit-only"] as const) {
    calls = [];
    optedIn = scenario !== "no-consent";
    inferenceOffers = [{ agent: "claude", model: "particle/shared", inference_mode: "free", preselect: "no_login", credits_required: scenario === "credit-only" }];
    const inherited = scenario === "inherited-shell";
    const x = bridge(`particle-default-${scenario}`, { keyless: scenario !== "own-login", env: inherited ? { ACPMUX_SESSION_ID: "unrelated" } : {} });
    try {
      const sessionId = await x.open();
      if (inherited) {
        new SessionStore(x.statePath).put("other", { agent: "claude", chat: "unrelated", threadId: "th_deleted", size: "sm", mode: "default", createdAt: 1 });
      }
      const text = scenario === "restored" ? '<restored_transcript note="restored">private history</restored_transcript>' : "hello";
      void x.cmux.request("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
      await until(created);
      if (inherited) expect(calls.some((c) => c.path === "GET /v1/threads/th_deleted")).toBe(false);
      if (scenario === "fresh" || inherited) expect(created()!.body).toMatchObject({ model: "particle/shared", inferenceMode: "free" });
      else expect(created()!.body).not.toHaveProperty("inferenceMode");
      if (scenario === "own-login") expect(created()!.body).toHaveProperty("credentials");
    } finally {
      x.b.close();
      inferenceOffers = [];
      optedIn = false;
    }
  }
}, 30_000);

test("a start the plan refuses makes no thread, and its folder and login are dropped", async () => {
  calls = [];
  admitAnswer = () => Response.json({ error: { code: "cloud.quota.vm_limit", message: "You are at your plan's machine limit." } }, { status: 402 });
  try {
    const x = bridge("refused", { env: { CMUX_CLOUD_V2_WARM_START: "off" } });
    const id = await x.open();
    const r = await x.prompt(id).catch((e: Error) => ({ stopReason: `error: ${e.message}` }));
    await sleep(SLOW);
    expect(created()).toBeUndefined();
    expect(JSON.stringify(r) + JSON.stringify(x.updates)).not.toContain("sk-secret-login");
    // A refusal read ahead is asked again at the prompt: what the person is told is the plan as it is now.
    const y = bridge("refused-ahead");
    const id2 = await y.open();
    await sleep(2 * SLOW);
    const n = calls.filter((c) => c.path === "POST /v1/plan/admit").length;
    admitAnswer = () => Response.json({ ok: true });
    void y.prompt(id2);
    await until(created);
    expect(calls.filter((c) => c.path === "POST /v1/plan/admit").length).toBe(n + 1);
    x.b.close();
    y.b.close();
  } finally {
    admitAnswer = () => Response.json({ ok: true });
  }
});

test("the events socket is open before the thread exists", async () => {
  calls = [];
  // A socket an earlier test's start opened may still be on its way in.
  await sleep(2 * SLOW);
  sockets = 0;
  const x = bridge("socket");
  const id = await x.open();
  expect(sockets).toBe(0); // not for a chat nobody sent in
  void x.prompt(id);
  await until(() => sockets > 0);
  expect(created()).toBeUndefined();
  await until(created);
  expect(sockets).toBe(1);
  x.b.close();
});

test("a login turned off after the chat opened is not carried, whatever was read ahead", async () => {
  const settings = join(dir, "settings.json");
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": true }');
  const env = { CMUX_CLOUD_V2_GH: join(dir, "gh"), CMUX_CLOUD_V2_GIT: join(dir, "git"), CMUX_NEXT_CONFIG_FILE: settings, PATH: process.env.PATH };
  const login = new GithubLogin({} as CloudClient, env);
  let ran = ghRuns();
  login.warm();
  // Only `gh auth status --json hosts` runs (1 call); `gh auth token` is NEVER called!
  await until(() => ghRuns() >= ran + 1);
  await sleep(2 * SLOW);
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": false }');
  expect(await login.startFieldsSoon()).toEqual({ github: { login: "not_carried", identity: { name: "Ada", email: "ada@example.test" } } });
  // On, and read ahead: taken as read, once (proxy metadata only, ZERO token); older than a minute, read again.
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": true }');
  ran = ghRuns();
  login.warm(1000);
  const first = await login.startFieldsSoon(2000);
  expect(first.github?.proxy).toEqual({ proxy: true, user: "octocat", host: "github.com" });
  expect("token" in (first.github ?? {})).toBe(false);
  expect(ghRuns()).toBe(ran + 1);
  login.warm(1000);
  await until(() => ghRuns() >= ran + 2);
  await sleep(2 * SLOW);
  const second = await login.startFieldsSoon(1000 + 61_000);
  expect(second.github?.proxy).toEqual({ proxy: true, user: "octocat", host: "github.com" });
  expect("token" in (second.github ?? {})).toBe(false);
  // Read ahead once, and again at the start: the first read was too old to stand for it.
  expect(ghRuns()).toBe(ran + 3);
});

test("a new chat's bridge opens on the harness list another bridge kept, and asks for the fresh one", async () => {
  calls = [];
  harnessesAnswered = 0;
  harnessDelay = 4 * SLOW;
  try {
    const first = bridge("kept");
    await first.open();
    expect(harnessesAnswered).toBeGreaterThan(0);
    first.b.close();
    // Another chat: another bridge on the same state folder.
    const n = calls.filter((c) => c.path === "GET /v1/harnesses").length;
    const answered = harnessesAnswered;
    const second = bridge("kept");
    const r = await second.cmux.request<{ models: { availableModels: { modelId: string }[] } }>("session/new", { mcpServers: [] });
    // Answered before Cloud said anything to this bridge.
    expect(harnessesAnswered).toBe(answered);
    expect(r.models.availableModels.map((m) => m.modelId)).toEqual(["claude/m1"]);
    await until(() => calls.filter((c) => c.path === "GET /v1/harnesses").length > n);
    second.b.close();
  } finally {
    harnessDelay = SLOW;
  }
});

test("the kept harness list ages out, is per control plane, and nothing kept on disk holds a login", async () => {
  const file = join(dir, "cache", "harnesses.json");
  keepHarnesses(file, "a|dev:x|", HARNESSES as never, 1000);
  expect(keptHarnesses(file, "a|dev:x|", 2000)).toHaveLength(1);
  expect(keptHarnesses(file, "b|dev:x|", 2000)).toBeUndefined();
  expect(keptHarnesses(file, "a|dev:x|", 1000 + HARNESSES_KEPT_MS)).toBeUndefined();
  writeFileSync(file, "{ nope");
  expect(keptHarnesses(file, "a|dev:x|", 2000)).toBeUndefined();
  // Every file the bridges above wrote: no model login, no GitHub token.
  const files = (d: string): string[] => (existsSync(d) ? readdirSync(d, { withFileTypes: true }).flatMap((e) => (e.isDirectory() ? files(join(d, e.name)) : [join(d, e.name)])) : []);
  for (const f of files(dir).filter((f) => !/\/(gh|git)$/.test(f))) {
    const text = readFileSync(f, "utf8");
    expect(text).not.toContain("sk-secret-login");
    expect(text).not.toContain("ghp_person");
  }
});

test("a picked environment is in the start, and a step of it that failed is a failed row in the chat, in its words", async () => {
  calls = [];
  const words = "the vault would not grant this machine the environment's secrets, so the chat started without them: API_KEY.";
  liveEvents = [
    (th) => ({ t: "tool", id: `env-${th}`, title: "Environment", status: "running" }),
    (th) => ({ t: "tool", id: `env-${th}`, title: "Environment", status: "failed", detail: words }),
  ];
  try {
    const x = bridge("environment");
    const id = await x.open();
    // The composer's pick, as the page sends it (cloudV2Moves.ts `cloud_environment`).
    await x.cmux.request("session/set_config_option", { sessionId: id, configId: "cloud_environment", value: "env_1" });
    void x.prompt(id);
    await until(created);
    expect(created()!.body).toMatchObject({ environmentId: "env_1" });
    await until(() => x.updates.some((u) => u.status === "failed"));
    const row = x.updates.find((u) => u.status === "failed")!;
    expect(row).toMatchObject({ sessionUpdate: "tool_call_update", title: "Environment", content: [{ type: "content", content: { type: "text", text: words } }] });
    expect(String(row.toolCallId)).toStartWith("env-th_");
    x.b.close();
  } finally {
    liveEvents = [];
  }
});

test("gh's accounts are marked by its own file, and not at all for a gh named outright", async () => {
  const { ghAccountsMark } = await import("../apps/cmux-bridge/src/github.ts");
  const cfg = join(dir, "gh-mark");
  mkdirSync(cfg, { recursive: true });
  expect(ghAccountsMark({ GH_CONFIG_DIR: cfg })).toBeUndefined();
  writeFileSync(join(cfg, "hosts.yml"), "github.com:\n  user: a\n");
  const first = ghAccountsMark({ GH_CONFIG_DIR: cfg });
  expect(first).toBeString();
  writeFileSync(join(cfg, "hosts.yml"), "github.com:\n  user: another\n");
  expect(ghAccountsMark({ GH_CONFIG_DIR: cfg })).not.toBe(first);
  expect(ghAccountsMark({ GH_CONFIG_DIR: cfg, CMUX_CLOUD_V2_GH: "/x/gh" })).toBeUndefined();
});

test("timing lines name steps only, and are off unless asked for", async () => {
  const lines: string[] = [];
  const off = timing({}, (l) => void lines.push(l));
  await off.span("x", async () => 1);
  off.mark("y");
  expect(lines).toEqual([]);
  const on = timing({ CMUX_CLOUD_V2_TIMING: "1" }, (l) => void lines.push(l));
  expect(await on.span("start.create", async () => 7)).toBe(7);
  await on.span("fails token=abc def", async () => Promise.reject(new Error("no"))).catch(() => {});
  on.mark("relay.first_text");
  expect(lines).toHaveLength(3);
  expect(lines[0]).toMatch(/^cv2-timing \d+ start\.create \+\d+\n$/);
  expect(lines[1]).toMatch(/^cv2-timing \d+ fails_token_abc_def \+\d+\n$/);
  expect(lines[2]).toMatch(/^cv2-timing \d+ relay\.first_text\n$/);
});

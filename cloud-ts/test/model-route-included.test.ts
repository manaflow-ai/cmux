import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import type { ChatEvent, ThreadInfo, ToMachine } from "@cloud-ts/protocol";
import type { AccountTokenResult, IncludedModels, ModelUsageResponse } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_ROUTE_ACCOUNT_TOKEN, MODEL_ROUTE_NS, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { CloudClient } from "@cloud-ts/client";
import { Ops } from "../packages/client/src/ops.ts";
import { accountAuth } from "../apps/cmux-bridge/src/auth.ts";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { setIncludedVouch, includedBody, includedModel, includedUpstream, jwtExpiry } from "../server/control/src/features/model-route/upstream.ts";
import { modelRouteFeature } from "../server/control/src/features/model-route.ts";
import { start } from "../server/control/src/main.ts";

// The models a cmux plan includes, on Cloud v2 (Austin, 2026-12-05: included inference is on by
// default for cmux NEXT Plus, Pro and Max). The whole flow against a fake cmux platform router:
// the cmux bridge signs in as the account and hands its token to the control plane
// (`account.token`); a Claude chat with no login of its own gets the model route on its machine;
// the harness's call reaches the router as that person, with Claude's model named the router's
// way; the router's 402 (the plan's credits used up) reaches the harness as it is; and
// `GET /v1/model-route/included` reads the plan's credits. No token is ever on the machine.

const ISSUER = "https://cmux-api.test/development";
const AUDIENCE = "api";
const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const originalClaude = process.env.CLOUD_TS_CLAUDE_ACP;
const dir = `/tmp/cloud-ts-included-test-${process.pid}`;
const tokenFile = `${dir}/token.json`;

let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");
async function jwt(claims: Record<string, unknown>) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, exp: Math.floor(Date.now() / 1000) + 600, ...claims }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}

// The cmux platform's model router, as far as this route uses it: Messages as the signed-in person
// (`pay: included`), the plan's read, and a 402 once the month's credits are used.
type Seen = { path: string; auth: string | null; body: Record<string, unknown>; effort: string | null; mode: string | null };
const seen: Seen[] = [];
const plan = { used: 0, monthly: 1_000, byDefault: undefined as string | undefined, sharedOnly: false };
beforeEach(() => {
  plan.used = 0;
  plan.byDefault = undefined;
  plan.sharedOnly = false;
  seen.length = 0;
});
const included = (): IncludedModels => ({
  state: "included",
  plan: "next_pro",
  plan_label: "Pro",
  models: [
    { id: "deepseek/deepseek-v4-pro", name: "DeepSeek V4 Pro" },
    { id: "particle-ai/particle-1", name: "Particle-1" },
    { id: "anthropic/claude-opus-5.5", name: "Claude Opus 5.5" },
  ],
  monthly_usd: 10,
  daily_usd: 2,
  used_usd: plan.used / 100,
  used_today_usd: plan.used / 100,
  monthly_credits: plan.monthly,
  daily_credits: 200,
  used_credits: plan.used,
  used_today_credits: plan.used,
  resets_at: Date.UTC(2027, 0, 1),
  ...(plan.byDefault ? { default_model: plan.byDefault } : {}),
});
const router = Bun.serve({
  port: 0,
  async fetch(req) {
    const url = new URL(req.url);
    if (req.method === "HEAD") return new Response(null, { status: 404 });
    const auth = req.headers.get("authorization");
    if (!auth?.startsWith("Bearer ") || jwtExpiry(auth.slice(7)) === null)
      return Response.json({ error: { code: "auth.unauthorized", message: "sign in" } }, { status: 401 });
    if (plan.sharedOnly) {
      const models = [{ id: "particle-ai/particle-1", name: "Particle-1", via: "Particle", zdr: false }];
      if (url.pathname === "/v1/inference/included") return Response.json({ ...included(), plan: "free", models });
      if (url.pathname === "/v1/inference/retention") return Response.json({ available: true, free: true, active: true, models });
    }
    if (url.pathname === "/v1/inference/included" && req.method === "GET") return Response.json(included());
    if (["/v1/inference/pinned/v1/messages", "/v1/inference/pinned/v1/messages/count_tokens"].includes(url.pathname) && req.method === "POST") {
      const body = (await req.json()) as Record<string, unknown>;
      seen.push({ path: url.pathname, auth, body, effort: req.headers.get("x-cmux-effort"), mode: req.headers.get("x-cmux-inference-mode") });
      if (url.pathname.endsWith("/count_tokens")) return Response.json({ input_tokens: 30 });
      if (plan.used >= plan.monthly)
        return Response.json(
          { error: { code: "inference.included.reached", message: "this team used the model usage included with Pro for this month", type: "insufficient_quota" } },
          { status: 402 },
        );
      plan.used += 17;
      return Response.json({ type: "message", model: body.model, content: [{ type: "text", text: "ok" }], usage: { input_tokens: 30, output_tokens: 2 } });
    }
    return new Response("no such fake route", { status: 404 });
  },
});
const ROUTER = `http://127.0.0.1:${router.port}/v1/inference`;
const env: Record<string, string | undefined> = {
  CLOUD_TS_JWT_ISSUER: ISSUER,
  CLOUD_TS_JWT_AUDIENCE: AUDIENCE,
  CLOUD_TS_JWT_TEAM_CLAIM: "team",
  CLOUD_TS_SIGNUP: "open",
  // No platform key: a Claude chat with no login of its own has only the plan's included models.
  CLOUD_TS_INCLUDED_UPSTREAM: ROUTER,
  // Even if a test accidentally forwards the fake personal key, only the local fixture sees it.
  CLOUD_TS_ANTHROPIC_UPSTREAM: ROUTER,
};

beforeAll(async () => {
  mkdirSync(dir, { recursive: true });
  process.env.CLOUD_TS_CLAUDE_ACP = `env FAKE_ACP_FLAGS=messages FAKE_ACP_STATE=${dir}/acp bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  env.CLOUD_TS_JWT_JWKS_URL = `http://127.0.0.1:${jwks.port}/jwks.json`;
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "operator-token", env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
});
afterAll(() => {
  if (originalClaude === undefined) delete process.env.CLOUD_TS_CLAUDE_ACP;
  else process.env.CLOUD_TS_CLAUDE_ACP = originalClaude;
  app.stop();
  jwks.stop(true);
  router.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

function bridge(extra: Record<string, string>) {
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/state`, ...extra },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  const open = async () => {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    return (await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] })).sessionId;
  };
  const prompt = (sessionId: string, t: string) => peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: t }] });
  const pick = (sessionId: string, model: string) =>
    peer.request("session/set_model", { sessionId, modelId: `claude/${model}`, _meta: { acpmux: { inferenceMode: "zdr" } } });
  return { open, prompt, pick, stop: () => proc.kill() };
}

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}
const as = (token: string) => ({ authorization: `Bearer ${token}` });
const threadsOf = async (token: string) => ((await (await fetch(`${app.url}/v1/threads`, { headers: as(token) })).json()) as { threads: ThreadInfo[] }).threads;
/** Call the real HTTP route without depending on a second machine command during a reconnect. */
const messageWithRouteToken = (routeToken: string, id: string | null, model = "claude-opus-5-5", suffix = "") =>
  fetch(`${app.url}/v1/model/anthropic/v1/messages${suffix}`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${routeToken}`,
      "content-type": "application/json",
      "x-cmux-inference-mode": "credits",
      ...(id === null ? {} : { [MODEL_ROUTE_THREAD_HEADER]: id }),
    },
    body: JSON.stringify({ model, max_tokens: 64, messages: [{ role: "user", content: "hi" }] }),
    signal: AbortSignal.timeout(5000),
  });

/** A Claude Code call from the thread's machine, with the route env the machine got (never a token of the person's). */
const fromMachine = (thread: ThreadInfo, model: string, threadId: string | null = thread.id) =>
  app.control.exec(thread.machineId!, [
    "/bin/sh",
    "-c",
    `curl -sS -w '\\n%{http_code}' "$ANTHROPIC_BASE_URL/v1/messages" -H "authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "x-cmux-inference-mode: credits" ${threadId ? `-H "${MODEL_ROUTE_THREAD_HEADER}: ${threadId}"` : ""} -H "content-type: application/json" -d '{"model":"${model}","max_tokens":64,"messages":[{"role":"user","content":"hi"}]}'`,
  ]);

test("a signed-in Cloud CLI chat gets a free reply through its machine and keeps its selection on the next turn", async () => {
  const token = await jwt({ sub: "cli-free", email: "cli-free@example.test", email_verified: true });
  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const run = async (args: string[], env: Record<string, string> = {}) => {
    const cmd = Bun.spawn(["bun", BRIDGE, "cloud", ...args, "--wait", "--timeout", "20", "--json"], {
      env: {
        PATH: process.env.PATH, HOME: dir,
        CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]),
        CMUX_CLOUD_V2_STATE: `${dir}/cli`, CMUX_CLOUD_V2_GITHUB_LOGIN: "off", ...env,
      },
      stdout: "pipe", stderr: "inherit",
    });
    const result = await new Response(cmd.stdout).json() as { thread_id: string; reply?: string; state?: string };
    expect(result).toMatchObject({ state: "ended", reply: "ok" });
    expect(await cmd.exited).toBe(0);
    return result.thread_id;
  };
  const model = "particle-ai/particle-1";
  plan.sharedOnly = true;
  const id = await run(["start-chat", "--prompt", "!messages first"]);
  expect(app.control.getThread(id)).toMatchObject({ agent: "claude", model, inferenceMode: "free" });
  const personal = { ANTHROPIC_API_KEY: "sk-test-unrelated" };
  await run(["send", id, "!messages second"], personal);
  await run(["start-chat", "--model", model, "--prompt", "!messages named"], personal);
  plan.sharedOnly = false;
  await run(["start-chat", "--inference-mode", "zdr", "--model", model, "--prompt", "!messages private"], personal);
  expect(seen.map((r) => [r.mode, r.body.model, r.body.messages])).toEqual(
    ["first", "second", "named", "private"].map((content) => [content === "private" ? "zdr" : "free", model, [{ role: "user", content }]]),
  );
  expect(seen.every((r) => r.auth === `Bearer ${token}`)).toBe(true);
}, 60_000);

test("the full flow: the bridge's account token runs a keyless Claude chat on the plan's included models", async () => {
  const token = await jwt({ sub: "cmux-pro-1", email: "pro@example.com", email_verified: true, name: "Pro" });
  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    expect((await b.prompt(sessionId, "hello included")).stopReason).toBe("end_turn");
    const [thread] = await until(async () => {
      const t = await threadsOf(token);
      return t.length && t[0]!.machineId ? t : null;
    });

    // The machine has the model route for Claude though the control plane has no Anthropic key, and never the token.
    const machineEnv = (await app.control.exec(thread!.machineId!, ["/bin/sh", "-c", "env"])).stdout;
    expect(machineEnv).toContain(`ANTHROPIC_BASE_URL=${app.url}/v1/model/anthropic`);
    expect(machineEnv).toMatch(/ANTHROPIC_AUTH_TOKEN=cmr_/);
    expect(machineEnv).not.toContain(token);

    // Claude Code's names become the router's: Opus is Claude Opus, Haiku the fast model, any other the default.
    seen.length = 0;
    for (const [asked, routed] of [
      ["claude-opus-5-5", "anthropic/claude-opus-5.5"],
      ["claude-haiku-4-5", "deepseek/deepseek-v4-flash"],
      ["claude-sonnet-5-5", "deepseek/deepseek-v4-pro"],
      ["particle-ai/particle-1", "particle-ai/particle-1"],
    ]) {
      const r = await until(async () => {
        const out = await fromMachine(thread!, asked!);
        return out.stdout.trim().endsWith("200") ? out : null;
      });
      expect(r.stdout).toContain(`"model":"${routed}"`);
    }
    expect(seen.map((s) => s.body.model)).toEqual(["anthropic/claude-opus-5.5", "deepseek/deepseek-v4-flash", "deepseek/deepseek-v4-pro", "particle-ai/particle-1"]);
    // As the person: their own cmux token, at the router's Messages path.
    expect(seen.every((s) => s.auth === `Bearer ${token}` && s.path === "/v1/inference/pinned/v1/messages")).toBe(true);
    expect(seen.every((s) => s.mode === "plan_zdr")).toBe(true);
    // Each call names the chat's reasoning level, which the router lets win over the request's own: none picked is
    // the model's default, and a level picked mid-chat is on the next call.
    expect(seen.every((s) => s.effort === "default")).toBe(true);

    // Each call is the thread's usage, paid by the plan.
    const usage = (await (await fetch(`${app.url}/v1/model-route/usage?threadId=${thread!.id}&rows=10`, { headers: as(token) })).json()) as ModelUsageResponse;
    expect(usage.rows?.length).toBe(4);
    expect(usage.rows?.every((r) => r.credential === "included" && r.status === 200)).toBe(true);

    // The plan's read: credits used so far, as the router answers them.
    const read = (await (await fetch(`${app.url}/v1/model-route/included`, { headers: as(token) })).json()) as IncludedModels;
    expect(read).toMatchObject({ state: "included", plan: "next_pro", plan_label: "Pro", monthly_credits: 1_000, used_credits: 68 });

    // A level picked mid-chat is on the next call.
    const picked = await fetch(`${app.url}/v1/threads/${thread!.id}/config`, { method: "POST", headers: { ...as(token), "content-type": "application/json" }, body: JSON.stringify({ effort: "high" }) });
    expect(picked.status).toBe(200);
    await fromMachine(thread!, "particle-ai/particle-1");
    expect(seen.at(-1)?.effort).toBe("high");

    // The router says Particle-1 serves on zero data retention: a chat with no model login now starts on it (the
    // status read says so, and Claude Code's default name is routed to it), with nothing to agree to.
    plan.byDefault = "particle-ai/particle-1";
    const status = (await (await fetch(`${app.url}/v1/model-route/inference`, { headers: as(token) })).json()) as { default?: { model: string; tier: string; consent_needed: boolean } };
    expect(status.default).toEqual({ agent: "claude", model: "particle-ai/particle-1", tier: "zdr", consent_needed: false } as never);
    expect((await fromMachine(thread!, "claude-sonnet-5-5")).stdout).toContain('"model":"particle-ai/particle-1"');
    expect((await fromMachine(thread!, "claude-haiku-4-5")).stdout).toContain('"model":"particle-ai/particle-1"');
    plan.byDefault = undefined;

    // The month's credits used up: the router's 402 reaches the harness as it is, with its words.
    plan.used = plan.monthly;
    const over = await fromMachine(thread!, "claude-opus-5-5");
    expect(over.stdout.trim().endsWith("402")).toBe(true);
    expect(over.stdout).toContain("inference.included.reached");
    plan.used = 0;

    // Changing the account's offer cannot share this unmarked chat's earlier paid ZDR turns.
    plan.sharedOnly = true;
    try {
      const shared = await (await fetch(`${app.url}/v1/model-route/inference`, { headers: as(token) })).json();
      expect(shared).toMatchObject({ default: { model: "particle-ai/particle-1", tier: "retained", consent_needed: false } });
      const before = seen.length;
      const bootToken = /^ANTHROPIC_AUTH_TOKEN=(cmr_\S+)$/m.exec(machineEnv)?.[1];
      expect(bootToken).toBeDefined();
      for (const alias of ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-4-5"]) {
        const refused = await messageWithRouteToken(bootToken!, thread!.id, alias);
        expect(refused.status).toBe(400);
        expect(await refused.text()).toContain("Start a new chat");
      }
      const client = new CloudClient({ baseUrl: app.url, token });
      const change = { model: "particle-ai/particle-1", inferenceMode: "free" as const };
      await app.control.pauseMachine(thread!.machineId!);
      await expect(client.configure(thread!.id, change)).rejects.toThrow("Start a new chat");
      await expect(client.createThread({ agent: "echo", forkSourceThreadId: thread!.id, ...change })).rejects.toThrow("Start a new chat");
      expect(app.control.getMachine(thread!.machineId!)?.state).toBe("paused");
      expect(seen).toHaveLength(before);
      expect((await client.thread(thread!.id)).inferenceMode).toBeUndefined();
    } finally {
      plan.sharedOnly = false;
    }
  } finally {
    b.stop();
    plan.used = 0;
    plan.byDefault = undefined;
  }
});

test("the bridge waits for its own model answer when a resume or unrelated picker update arrives first", async () => {
  const token = await jwt({ sub: "bridge-confirm", email: "bridge-confirm@example.test", email_verified: true });
  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const b = bridge({ CMUX_CLOUD_V2_AGENT: "claude", CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const session = await b.open();
    await b.prompt(session, "!config");
    const [thread] = await threadsOf(token);
    const id = thread!.id;
    const link = await app.control.waitLink(thread!.machineId!);
    const send = link.send;
    const selected = "particle-ai/particle-1";
    await b.pick(session, selected);
    expect(app.control.getThread(id)).toMatchObject({ model: selected, inferenceMode: "zdr" });
    // Before the machine receives this change, deliver a stale confirmation and a fresh notification.
    link.send = (m) => {
      if (m.op === "session.config" && m.sessionId === thread!.sessionId) {
        app.control.append(id, { t: "config", options: { model: m.model }, configMid: "stale" });
        app.control.append(id, { t: "config", options: { model: selected } });
      }
      send(m);
    };
    try {
      await expect(b.pick(session, "particle-ai/unknown")).rejects.toThrow("could not set model");
    } finally {
      link.send = send;
    }
    expect(app.control.getThread(id)).toMatchObject({ model: selected, inferenceMode: "zdr" });
    await b.prompt(session, "!messages after rejection");
    expect(seen).toHaveLength(1);
    expect(seen[0]).toMatchObject({ mode: "zdr", body: { model: selected } });
  } finally {
    b.stop();
  }
}, 30_000);

test("a refused Cloud model never replaces the accepted model for messages, token counts or resume", async () => {
  const token = await jwt({ sub: "model-refusal", email: "model-refusal@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  await (await fetch(`${app.url}/v1/model-route/inference`, { headers: { ...as(token), "x-cmux-account-token": token } })).json();
  const model = "particle-ai/particle-1";
  const inferenceMode = "zdr";
  const { id } = await client.createThread({ agent: "claude", prompt: "!config", model: "alpha", inferenceMode });
  await until(() => app.control.getThread(id)?.marks.turn_end !== undefined);
  await client.configure(id, { model, inferenceMode });
  await until(() => app.control.getThread(id)?.options?.model === model);
  const ready = await client.thread(id);
  expect(ready.model).toBe(model);
  const routeToken = modelRouteFeature.of(app.control.ctx).mint(ready.machineId!);
  const refused = "particle-ai/unknown";
  await client.configure(id, { model: refused, inferenceMode });
  await until(() => app.control.events(id).some(({ ev }) => ev.t === "error" && ev.message.includes(refused)));
  for (const suffix of ["", "/count_tokens"]) {
    const response = await messageWithRouteToken(routeToken, id, "claude-opus-5-5", suffix);
    expect(response.status).toBe(200);
    await response.text();
  }
  expect(seen.map((r) => [r.path, r.mode, r.body.model])).toEqual(
    ["", "/count_tokens"].map((suffix) => [`/v1/inference/pinned/v1/messages${suffix}`, inferenceMode, model]),
  );
  expect(await client.thread(id)).toMatchObject({ model, inferenceMode, options: { model } });
  // A cold machine must load the accepted model too, before the next prompt reaches the router.
  const link = await app.control.waitLink(ready.machineId!);
  const send = link.send;
  let resumeModel: string | undefined;
  link.send = (m) => {
    if (m.op === "session.prompt" && m.sessionId === ready.sessionId) resumeModel = m.resume?.model;
    send(m);
  };
  try {
    await client.prompt(id, "!messages after refusal", { inferenceMode });
    await until(() => seen.length === 3);
    expect(resumeModel).toBe(model);
    expect(seen.at(-1)).toMatchObject({ mode: inferenceMode, body: { model } });
  } finally {
    link.send = send;
  }
}, 30_000);

test("generic settings cannot bypass a Cloud chat's confirmed model", async () => {
  const token = await jwt({ sub: "generic-model", email: "generic-model@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  await (await fetch(`${app.url}/v1/model-route/inference`, { headers: { ...as(token), "x-cmux-account-token": token } })).json();
  const model = "particle-ai/particle-1";
  const inferenceMode = "zdr";
  const { id } = await client.createThread({ agent: "claude", prompt: "!config", model, inferenceMode, config: { fast: "on" } });
  await until(() => app.control.getThread(id)?.marks.turn_end !== undefined);
  const ready = await client.thread(id);
  const link = await app.control.waitLink(ready.machineId!);
  const send = link.send;
  const changes: ToMachine[] = [];
  link.send = (m) => {
    if (m.op === "session.config" && m.sessionId === ready.sessionId) changes.push(m);
    send(m);
  };
  try {
    // Both the older and pinned endpoints, including a mixed patch, must refuse before sending anything.
    await expect(client.configure(id, { config: { model: "beta" } })).rejects.toThrow("model field");
    await expect(client.configure(id, { inferenceMode, model: "alpha", config: { model: "beta", fast: "off" } })).rejects.toThrow("model field");
    // The id is adapter-specific. Only its category says what this picker controls.
    const config = ready.options!.config!.map((c) => c.category === "model" ? { ...c, id: "engine" } : c);
    app.control.updateThread(id, { options: { ...ready.options, config } });
    await expect(client.configure(id, { inferenceMode, config: { engine: "beta" } })).rejects.toThrow("model field");
    await expect(client.createThread({ agent: "claude", model, inferenceMode, config: { model: "beta" } })).rejects.toThrow("model field");
    await expect(client.createThread({ agent: "claude", forkSourceThreadId: id, config: { engine: "beta" } })).rejects.toThrow("model field");
    expect(changes).toHaveLength(0);
    const current = await client.thread(id);
    expect(current).toMatchObject({ model, inferenceMode, options: { model } });
    expect(current.config).toEqual({ fast: "on" });
    expect(current.pendingInference).toBeUndefined();
    // A record written by an older controller must not replay a second model on a cold machine.
    app.control.updateThread(id, { config: { fast: "on", model: "beta", engine: "alpha" } });
    await client.configure(id, { inferenceMode, config: { fast: "off" } });
    expect(changes).toHaveLength(1);
    expect(changes[0]).toMatchObject({ op: "session.config", resume: { model }, config: { fast: "off" } });
    if (changes[0]?.op === "session.config") expect(changes[0].resume?.config).toEqual({ fast: "on" });
    expect((await client.thread(id)).config).toEqual({ fast: "off" });
    const routeToken = modelRouteFeature.of(app.control.ctx).mint(ready.machineId!);
    for (const suffix of ["", "/count_tokens"]) {
      const response = await messageWithRouteToken(routeToken, id, "beta", suffix);
      expect(response.status).toBe(200);
      await response.text();
    }
    expect(seen.map((r) => [r.mode, r.body.model])).toEqual([[inferenceMode, model], [inferenceMode, model]]);
  } finally {
    link.send = send;
  }
}, 30_000);

test("a pending or rejected first model change cannot authorize prepaid inference", async () => {
  const token = await jwt({ sub: "unconfirmed-model", email: "unconfirmed-model@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  await (await fetch(`${app.url}/v1/model-route/inference`, { headers: { ...as(token), "x-cmux-account-token": token } })).json();
  const { id } = await client.createThread({ agent: "claude", model: "alpha", prompt: "!config" });
  await until(() => app.control.getThread(id)?.marks.turn_end !== undefined);
  const thread = await client.thread(id);
  const link = await app.control.waitLink(thread.machineId!);
  const send = link.send;
  const refused = "particle-ai/unknown";
  const held: ToMachine[] = [];
  link.send = (m) => {
    if (m.op === "session.config" && m.sessionId === thread.sessionId) held.push(m);
    else send(m);
  };
  try {
    await client.configure(id, { model: refused, inferenceMode: "zdr" });
    expect(held).toHaveLength(1);
    const route = modelRouteFeature.of(app.control.ctx);
    // A resume, notification or error from an earlier setting can arrive before the answer.
    // Even an unsolicited report of the requested model must not authorize a charge.
    const report = (ev: ChatEvent) =>
      app.control.onMachineMessage(thread.machineId!, link, { op: "session.event", sessionId: thread.sessionId, ev });
    report({ t: "config", options: { model: "alpha" } });
    report({ t: "error", message: "could not set effort high" });
    report({ t: "config", options: { model: refused } });
    expect(await client.thread(id)).toMatchObject({ model: "alpha", pendingInference: { model: refused } });
    await expect(client.configure(id, { model: "other", inferenceMode: "free_zdr" })).rejects.toThrow("still being confirmed");
    expect(() => route.setCredentials(id, { env: { ANTHROPIC_API_KEY: "sk-test-during-config" } })).toThrow("personal login");
    const inflight = await messageWithRouteToken(route.mint(thread.machineId!), id, refused);
    expect(inflight.status).toBe(503);
    await inflight.text();
    expect(seen).toHaveLength(0);
  } finally {
    link.send = send;
    for (const m of held) send(m);
  }
  await until(() => app.control.events(id).some(({ ev }) => ev.t === "error" && ev.message.includes(refused)));
  const after = await client.thread(id);
  expect(after.model).toBe("alpha");
  expect(after.inferenceMode).toBeUndefined();
  expect(after.pendingInference).toBeUndefined();
  await client.configure(id, { model: "particle-ai/particle-1", inferenceMode: "free_zdr" });
  await until(() => app.control.getThread(id)?.inferenceMode === "free_zdr");
  expect(await client.thread(id)).toMatchObject({ model: "particle-ai/particle-1", inferenceMode: "free_zdr" });
}, 30_000);

test("model changes require a confirming machine and a late answer cannot override a retry", async () => {
  const token = await jwt({ sub: "model-retry", email: "model-retry@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  const { id } = await client.createThread({ agent: "claude", model: "alpha", prompt: "!config" });
  await until(() => app.control.getThread(id)?.marks.turn_end !== undefined);
  const thread = await client.thread(id);
  const link = await app.control.waitLink(thread.machineId!);
  const send = link.send;
  const confirms = link.confirmsConfig;
  const model = "particle-ai/particle-1";
  const pick = () => client.configure(id, { model, inferenceMode: "zdr" });
  try {
    link.confirmsConfig = false;
    await expect(pick()).rejects.toThrow("Update the Cloud agent");
    expect((await client.thread(id)).pendingInference).toBeUndefined();
    link.confirmsConfig = confirms;
    link.send = (m) => { if (m.op !== "session.config" || m.sessionId !== thread.sessionId) send(m); };
    const first = await pick();
    const pending = (await client.thread(id)).pendingInference!;
    expect(pending.mid).toBe(first.configMid!);
    // Move only the saved request time back. A lost socket answer must allow an explicit retry.
    app.control.updateThread(id, { pendingInference: { ...pending, at: Date.now() - 20_000 } });
    const retry = await client.configure(id, { model, inferenceMode: "free_zdr" });
    expect(retry.configMid).not.toBe(first.configMid);
    const confirm = (configMid?: string) => app.control.onMachineMessage(thread.machineId!, link, {
      op: "session.event", sessionId: thread.sessionId, ev: { t: "config", options: { model }, configMid },
    });
    confirm(first.configMid);
    expect((await client.thread(id)).inferenceMode).toBeUndefined();
    expect((await client.thread(id)).pendingInference?.mid).toBe(retry.configMid!);
    confirm(retry.configMid);
    expect(await client.thread(id)).toMatchObject({ model, inferenceMode: "free_zdr" });
    expect((await client.thread(id)).pendingInference).toBeUndefined();
    app.control.onMachineMessage(thread.machineId!, link, { op: "session.got", mid: retry.configMid! });
  } finally {
    link.confirmsConfig = confirms;
    link.send = send;
  }
}, 30_000);

test("the owner's Cloud route survives a settings change and machine headers never choose a billing or retention mode", async () => {
  const token = await jwt({ sub: "cmux-mode-pin", email: "mode-pin@example.com", email_verified: true });
  const model = "particle-ai/particle-1";
  const client = new CloudClient({ baseUrl: app.url, token });
  const auth = { ...as(token), "x-cmux-account-token": token };
  await (await fetch(`${app.url}/v1/model-route/inference`, { headers: auth })).json();
  // An echo session exercises the real machine-to-control model route without a provider credential.
  const started = await client.createThread({ agent: "echo", prompt: "route test", model, inferenceMode: "free_zdr" });
  const ready = await until(() => {
    const t = app.control.getThread(started.id);
    return t?.machineId && t.marks.turn_end !== undefined ? t : null;
  });
  // All three chats use the same machine bearer. Exercise the HTTP handler directly so the
  // machine's command socket can reconnect without losing a one-shot exec. The full-flow test
  // above independently checks the actual boot environment and calls from the machine.
  const routeToken = modelRouteFeature.of(app.control.ctx).mint(ready.machineId!);
  const callRoute = (id: string | null) => messageWithRouteToken(routeToken, id);
  // Echo has no picker. The HTTP response only queues the change. Until its matching
  // refusal arrives, the route correctly returns 503 and another pick cannot start.
  const refusedPick = async (id: string, choice: string) => {
    const { configMid } = await client.configure(id, { model: choice });
    expect(configMid).toBeString();
    await until(() => app.control.events(id).some(({ ev }) => ev.t === "error" && ev.configMid === configMid));
    const thread = await client.thread(id);
    expect(thread.pendingInference).toBeUndefined();
    expect(thread.model).toBe(model);
  };
  try {
    const check = async (mode: string, thread = ready) => {
      const before = seen.length;
      const out = await callRoute(thread.id);
      expect(out.status).toBe(200);
      await out.text();
      expect(seen).toHaveLength(before + 1);
      expect(seen.at(-1)).toMatchObject({ mode, body: { model } });
    };
    await check("free_zdr");
    // A chat pinned to an included route cannot be switched to a BYO provider by handing it
    // credentials after start. The refusal must leave the original route in force.
    const credentials = await fetch(`${app.url}/v1/model-route/threads/${ready.id}/credentials`, {
      method: "PUT",
      headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify({ env: { ANTHROPIC_API_KEY: "sk-test-pinned-route" } }),
    });
    expect(credentials.status).toBe(400);
    expect((await credentials.json()) as { error?: string }).toMatchObject({ error: expect.stringContaining("inference mode") });
    const inherited = await fetch(`${app.url}/v1/threads`, {
      method: "POST",
      headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify({
        agent: "echo",
        model,
        inferenceMode: "free_zdr",
        forkSourceThreadId: ready.id,
        credentials: { env: { ANTHROPIC_API_KEY: "sk-test-inherited-route" } },
      }),
    });
    expect(inherited.status).toBe(400);
    expect((await inherited.json()) as { error?: string }).toMatchObject({ error: expect.stringContaining("inference mode") });
    await check("free_zdr");
    // The trial is over and shared data has become active. Reopening the old chat cannot select that route.
    plan.sharedOnly = true;
    await (await fetch(`${app.url}/v1/model-route/inference`, { headers: auth })).json();
    await refusedPick(ready.id, model);
    expect((await client.thread(ready.id)).inferenceMode).toBe("free_zdr");
    await check("free_zdr");
    const teammate = { kind: "user" as const, userId: "another-member", teamId: ready.teamId!, role: "member" as const };
    await expect(app.control.configure(ready.id, { model, inferenceMode: "zdr" }, teammate)).rejects.toThrow("Only the chat owner");
    await expect(client.configure(ready.id, { model, inferenceMode: "free" })).rejects.toThrow("Start a new chat");
    await refusedPick(ready.id, "particle-ai/another-model");
    expect((await client.thread(ready.id)).inferenceMode).toBe("free_zdr");
    await expect(client.createThread({ agent: "echo", model, forkSourceThreadId: ready.id, inferenceMode: "free" })).rejects.toThrow("Start a new chat");
    await expect(client.createThread({ agent: "echo", model, inferenceMode: "credits" as never })).rejects.toThrow("Unknown inference mode");
    const shared = await client.createThread({ agent: "echo", prompt: "new shared chat", model, machineId: ready.machineId!, inferenceMode: "free" });
    const sharedReady = await until(() => {
      const t = app.control.getThread(shared.id);
      return t?.machineId && t.marks.turn_end !== undefined ? t : null;
    });
    expect(sharedReady.machineId).toBe(ready.machineId);
    const count = seen.length;
    for (const id of [null, "unknown-thread"]) {
      const result = await callRoute(id);
      expect(result.status).toBe(400);
      await result.text();
    }
    expect(seen.length).toBe(count);
    await check("free", sharedReady);
    plan.sharedOnly = false;
    await (await fetch(`${app.url}/v1/model-route/inference`, { headers: auth })).json();
    await check("free", sharedReady);
    // A free chat cannot become chargeable through an in-place model change or a fork.
    for (const thread of [ready, sharedReady]) {
      await expect(client.configure(thread.id, { model, inferenceMode: "zdr" })).rejects.toThrow("Start a new chat");
      await expect(client.createThread({ agent: "echo", model, forkSourceThreadId: thread.id, inferenceMode: "zdr" })).rejects.toThrow("Start a new chat");
    }
    await check("free", sharedReady);
    await refusedPick(ready.id, model);
    await check("free_zdr");
    const paid = await client.createThread({ agent: "echo", prompt: "new private chat", model, machineId: ready.machineId!, inferenceMode: "zdr" });
    const paidReady = await until(() => {
      const t = app.control.getThread(paid.id);
      return t?.machineId && t.marks.turn_end !== undefined ? t : null;
    });
    plan.sharedOnly = true;
    await (await fetch(`${app.url}/v1/model-route/inference`, { headers: auth })).json();
    await expect(client.configure(paid.id, { model, inferenceMode: "free" })).rejects.toThrow("Start a new chat");
    await refusedPick(paid.id, "particle-ai/another-model");
    expect((await client.thread(paid.id)).inferenceMode).toBe("zdr");
    await refusedPick(paid.id, model);
    await check("zdr", paidReady);
  } finally {
    plan.sharedOnly = false;
    plan.used = 0;
  }
});

test("another person's call never carries this person's token, and a person with none is told to sign in", async () => {
  const token = await jwt({ sub: "cmux-pro-2", email: "two@example.com", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  // A thread of a person whose bridge sent no token: the route says to sign in, in the harness's error shape.
  const res = await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    headers: { ...as(token), "content-type": "application/json" },
    body: JSON.stringify({ agent: "echo", prompt: "no token" }),
  });
  const { thread } = (await res.json()) as { thread: ThreadInfo };
  const ready = await until(async () => {
    const t = app.control.getThread(thread.id);
    return t?.machineId && (t.marks.turn_end !== undefined || t.status === "error") ? t : null;
  });
  const refused = await fromMachine(ready, "claude-opus-5-5");
  expect(refused.stdout.trim().endsWith("401")).toBe(true);
  expect(refused.stdout).toContain("Open cmux and sign in to continue");
  expect((await (await fetch(`${app.url}/v1/model-route/included`, { headers: as(token) })).json()) as IncludedModels).toEqual({
    state: "unavailable",
    reason: "signed_out",
  });

  // The account token ext: a JWT that has not expired is kept; anything else is refused.
  const live = client.live(() => {});
  try {
    const send = (t: string) => live.ext<AccountTokenResult>(MODEL_ROUTE_NS, MODEL_ROUTE_ACCOUNT_TOKEN, { token: t });
    expect(await send("not-a-jwt")).toEqual({ error: "token is not a cmux account token" });
    expect(await send(await jwt({ sub: "cmux-pro-2", exp: Math.floor(Date.now() / 1000) - 5 }))).toEqual({ error: "token has expired" });
    const kept = await send(token);
    expect("ok" in kept && kept.expiresAt).toBe(jwtExpiry(token)!);
    seen.length = 0;
    const ok = await until(async () => {
      const out = await fromMachine(ready, "claude-opus-5-5");
      return out.stdout.trim().endsWith("200") ? out : null;
    });
    expect(ok.stdout).toContain("anthropic/claude-opus-5.5");
    expect(seen.map((s) => s.auth)).toEqual([`Bearer ${token}`]);
  } finally {
    live.close();
  }
});

test("a host that vouches for a machine's owner serves an included call with no account token held", async () => {
  // The platform's Worker knows each machine's owner durably: a chat keeps running after this plane restarts and
  // while the person's own cmux is closed, where a handed account token (memory only) is gone.
  const token = await jwt({ sub: "cmux-pro-3", email: "three@example.com", email_verified: true });
  const res = await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    headers: { ...as(token), "content-type": "application/json" },
    body: JSON.stringify({ agent: "echo", prompt: "vouched" }),
  });
  const { thread } = (await res.json()) as { thread: ThreadInfo };
  const ready = await until(async () => {
    const t = app.control.getThread(thread.id);
    return t?.machineId && (t.marks.turn_end !== undefined || t.status === "error") ? t : null;
  });
  // No host vouches: the person is told to sign in.
  expect((await fromMachine(ready, "claude-opus-5-5")).stdout).toContain("Open cmux and sign in to continue");
  const word = await jwt({ sub: "host-vouched" });
  const asked: string[] = [];
  let refuse = false;
  setIncludedVouch(async (machineId) => {
    asked.push(machineId);
    return refuse ? undefined : word;
  });
  try {
    seen.length = 0;
    const ok = await fromMachine(ready, "claude-opus-5-5");
    expect(ok.stdout.trim().endsWith("200")).toBe(true);
    // The call and the router read that names the model both went with the host's word, for this machine only.
    expect(seen.map((s) => s.auth)).toEqual([`Bearer ${word}`]);
    expect(new Set(asked)).toEqual(new Set([ready.machineId!]));
    // A host that will not vouch (the owner left the team): the call is refused, and nothing is sent upstream.
    refuse = true;
    seen.length = 0;
    const refused = await fromMachine(ready, "claude-opus-5-5");
    expect(refused.stdout.trim().endsWith("401")).toBe(true);
    expect(seen).toEqual([]);
  } finally {
    setIncludedVouch(undefined);
  }
});

test("the bridge hands each freshly minted account token on, and a fixed token never", async () => {
  const handed: string[] = [];
  let n = 0;
  const opts: { baseUrl: string; token?: string; fetch?: typeof fetch } = { baseUrl: "http://127.0.0.1:1", fetch: (async () => new Response("{}")) as unknown as typeof fetch };
  const auth = accountAuth(opts, ["mint"], { run: async () => JSON.stringify({ access_token: `a.b${++n}.c`, expires_in: 600 }), onToken: (t) => handed.push(t) });
  await opts.fetch!("http://127.0.0.1:1/v1/x");
  auth.close();
  expect(handed).toEqual(["a.b1.c"]);
  const fixed: string[] = [];
  accountAuth({ baseUrl: "http://127.0.0.1:1", token: "cmux_pat_x" }, ["mint"], { onToken: (t) => fixed.push(t) });
  expect(fixed).toEqual([]);
});

test("a Claude session is given the route whatever its machine was booted with", async () => {
  // A standby made before included models were turned on here has no route in its own environment: the first chat
  // that took it ended "Authentication required". The session start hands the route over, and so does a resume.
  const token = await jwt({ sub: "cmux-pro-4", email: "four@example.com", email_verified: true });
  const res = await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    headers: { ...as(token), "content-type": "application/json" },
    body: JSON.stringify({ agent: "echo", prompt: "standby" }),
  });
  const { thread } = (await res.json()) as { thread: ThreadInfo };
  const ready = await until(async () => {
    const t = app.control.getThread(thread.id);
    return t?.machineId && (t.marks.turn_end !== undefined || t.status === "error") ? t : null;
  });
  const feature = app.control.features.find((f) => f.name === "model-route")!;
  const machine = app.control.getMachine(ready.machineId!)!;
  const claude = { ...ready, agent: "claude" } as ThreadInfo;
  const started = await feature.beforeSessionStart!({ thread: claude, machine, req: {} as never }, app.control.ctx);
  const env = (started as { env?: Record<string, string> } | undefined)?.env;
  expect(env?.ANTHROPIC_BASE_URL).toBe(`${app.url}/v1/model/anthropic`);
  expect(env?.ANTHROPIC_AUTH_TOKEN?.startsWith("cmr_")).toBe(true);
  expect(env?.ANTHROPIC_CUSTOM_HEADERS).toBe(`${MODEL_ROUTE_THREAD_HEADER}: ${ready.id}`);
  // The same route for a session the machine lost, with the same token: a prompt mints nothing.
  expect(feature.sessionEnv!(claude, app.control.ctx)).toEqual(env!);
  // The token is good for this machine's calls.
  const word = await jwt({ sub: "host-vouched-4" });
  setIncludedVouch(async () => word);
  try {
    const out = await app.control.exec(ready.machineId!, [
      "/bin/sh",
      "-c",
      `curl -sS -o /dev/null -w '%{http_code}' "${env!.ANTHROPIC_BASE_URL}/v1/messages" -H "authorization: Bearer ${env!.ANTHROPIC_AUTH_TOKEN}" -H "${env!.ANTHROPIC_CUSTOM_HEADERS}" -H "content-type: application/json" -d '{"model":"claude-opus-5-5","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}'`,
    ]);
    expect(out.stdout.trim()).toBe("200");
  } finally {
    setIncludedVouch(undefined);
  }
  // An agent with no model family gets nothing.
  expect(await feature.beforeSessionStart!({ thread: ready, machine, req: {} as never }, app.control.ctx)).toBeUndefined();
});

test("included upstream, model names and bodies", () => {
  expect(includedUpstream({})).toBeNull();
  expect(includedUpstream({ CLOUD_TS_INCLUDED_UPSTREAM: "off" })).toBeNull();
  expect(includedUpstream({ CLOUD_TS_INCLUDED_UPSTREAM: "ftp://x" })).toBeNull();
  expect(includedUpstream({ CLOUD_TS_INCLUDED_UPSTREAM: "https://cmux.com/v1/inference/" })).toBe("https://cmux.com/v1/inference");
  expect(includedModel({}, "claude-opus-5-5")).toBe("anthropic/claude-opus-5.5");
  // Claude Code's own default is an Opus name: where the router does not offer Claude Opus to the person, the call
  // runs on the default model; where it does, or nothing is known of what it offers, on Claude Opus.
  const offered = new Set(["particle-ai/particle-1"]);
  expect(includedModel({}, "claude-opus-5-5", "particle-ai/particle-1", offered)).toBe("particle-ai/particle-1");
  expect(includedModel({}, "claude-opus-5-5", "particle-ai/particle-1", new Set(["anthropic/claude-opus-5.5"]))).toBe("anthropic/claude-opus-5.5");
  expect(includedModel({}, "claude-opus-5-5", "particle-ai/particle-1")).toBe("anthropic/claude-opus-5.5");
  expect(includedModel({}, "claude-opus-5-5", undefined, offered)).toBe("anthropic/claude-opus-5.5");
  expect(includedModel({ CLOUD_TS_INCLUDED_MODEL: "particle-ai/particle-1" }, "sonnet")).toBe("particle-ai/particle-1");
  expect(includedModel({}, "moonshotai/kimi-k2.7-code")).toBe("moonshotai/kimi-k2.7-code");
  const dec = (b: ArrayBuffer | undefined) => JSON.parse(new TextDecoder().decode(b));
  expect(dec(includedBody({}, new TextEncoder().encode('{"model":"claude-haiku-4-5","stream":true}').buffer as ArrayBuffer))).toEqual({
    model: "deepseek/deepseek-v4-flash",
    stream: true,
  });
  const raw = new TextEncoder().encode("not json").buffer as ArrayBuffer;
  expect(includedBody({}, raw)).toBe(raw);
  expect(jwtExpiry("a.b.c")).toBeNull();
});

test("a personal login blocks inference changes before wake and when it arrives during wake", async () => {
  const token = await jwt({ sub: "personal-wake", email: "personal-wake@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  const { id } = await client.createThread({ agent: "echo", prompt: "initial" });
  const ready = await until(() => {
    const t = app.control.getThread(id);
    return t?.machineId && t.marks.turn_end !== undefined ? t : null;
  });
  const route = modelRouteFeature.of(app.control.ctx);
  const login = { env: { ANTHROPIC_API_KEY: "sk-test-personal-wake" } };
  const model = "particle-ai/particle-1";
  route.setCredentials(id, login);
  await app.control.pauseMachine(ready.machineId!);
  for (const inferenceMode of ["free_zdr", "zdr"] as const) {
    await expect(client.configure(id, { model, inferenceMode })).rejects.toThrow("personal login");
    expect(app.control.getMachine(ready.machineId!)?.state).toBe("paused");
  }
  // A credential refresh racing a valid change must be checked again after the link resolves.
  route.clearCredentials(id);
  const pending = app.control.configure(id, { model, inferenceMode: "free_zdr" });
  route.setCredentials(id, login);
  await expect(pending).rejects.toThrow("personal login");
  expect(app.control.getThread(id)?.inferenceMode).toBeUndefined();
  expect(app.control.getThread(id)?.model).not.toBe(model);
});

test("a server that ignores inference modes cannot accept a pinned start, retry, send, steer or setting", async () => {
  const id = "th_old";
  const inferenceMode = "free_zdr";
  const model = "particle-ai/particle-1";
  const writes: { path: string; mode?: string }[] = [];
  let unknown = true;
  const client = new CloudClient({
    baseUrl: "http://127.0.0.1",
    fetch: (async (input, init) => {
      const path = new URL(String(input)).pathname;
      if (init?.method === "GET" && path === `/v1/threads/${id}`)
        return Response.json({ thread: { id, inferenceMode, marks: { session_ready: 1 }, status: "idle", lastSeq: 1 } });
      writes.push({ path, mode: JSON.parse(String(init?.body)).inferenceMode });
      if (unknown && path.startsWith("/v1/pinned/")) return new Response("not found", { status: 404 });
      return Response.json({ thread: { id }, promptId: "accepted" });
    }) as typeof fetch,
  });
  const ops = new Ops(client);
  const start = () => client.createThread({ agent: "claude", model, inferenceMode, prompt: "start", clientRef: "retry" });
  const unsupported = "does not support the selected inference mode";
  await expect(start()).rejects.toThrow(unsupported);
  await expect(start()).rejects.toThrow(unsupported);
  await expect(ops.chatSend({ thread: id, text: "next" })).rejects.toThrow(unsupported);
  await expect(ops.chatSend({ thread: id, text: "more", steer: true })).rejects.toThrow(unsupported);
  await expect(ops.chatConfig({ thread: id, model })).rejects.toThrow(unsupported);
  await expect(ops.chatConfig({ thread: id, effort: "high" })).rejects.toThrow(unsupported);
  expect(writes).toEqual(["", "", "/th_old/prompt", "/th_old/prompt", "/th_old/config", "/th_old/config"]
    .map((suffix) => ({ path: "/v1/pinned/threads" + suffix, mode: inferenceMode })));
  unknown = false;
  await expect(start()).rejects.toThrow("Cloud did not confirm");
  expect((await client.createThread({ agent: "echo" })).id).toBe(id);
  expect((await client.prompt(id, "legacy")).promptId).toBe("accepted");
  expect(writes.slice(-2).map((w) => w.path)).toEqual(["/v1/threads", "/v1/threads/th_old/prompt"]);
});

test("pinned HTTP requests authenticate, deduplicate and check the saved mode before dispatch", async () => {
  const token = await jwt({ sub: "pinned-writes", email: "pinned-writes@example.test", email_verified: true });
  const client = new CloudClient({ baseUrl: app.url, token });
  const body = { agent: "echo", prompt: "once", clientRef: "pinned-retry", inferenceMode: "free_zdr" } as const;
  const base = "/v1/pinned/threads";
  const unauthorized = await fetch(app.url + base, { method: "POST", body: JSON.stringify(body) });
  expect(unauthorized.status).toBe(401);
  for (const inferenceMode of [undefined, "unknown"]) {
    await expect(client.call("POST", base, { ...body, inferenceMode })).rejects.toThrow("Unknown inference mode");
  }
  expect(await client.threads()).toHaveLength(0);
  const { id } = await client.createThread(body);
  expect((await client.createThread(body)).id).toBe(id);
  await expect(client.createThread({ ...body, inferenceMode: "free" })).rejects.toThrow("Start a new chat");
  await until(() => app.control.getThread(id)?.marks.turn_end !== undefined);
  const userEvents = () => app.control.events(id).flatMap(({ ev }) => ev.t === "user" ? [ev.text] : []);
  for (const inferenceMode of [undefined, "free", "unknown"]) {
    for (const steer of [true, false])
      await expect(client.call("POST", `${base}/${id}/prompt`, { text: "blocked", steer, inferenceMode })).rejects.toThrow("Start a new chat");
    await expect(client.call("POST", `${base}/${id}/config`, { effort: "high", inferenceMode }))
      .rejects.toThrow(inferenceMode === "free" ? "Start a new chat" : "Unknown inference mode");
  }
  expect(userEvents()).toEqual(["once"]);
  expect((await client.thread(id)).effort).not.toBe("high");
  await client.configure(id, { effort: "high", inferenceMode: body.inferenceMode });
  expect(await client.thread(id)).toMatchObject({ effort: "high", inferenceMode: body.inferenceMode });
  const submission = { inferenceMode: body.inferenceMode, submissionId: "pinned-second" };
  const next = await client.prompt(id, "next", submission);
  const retry = await client.prompt(id, "next", submission);
  expect(retry.promptId).toBe(next.promptId);
  expect(retry.replayFrom).toBeNumber();
  await expect(client.prompt(id, "next", { ...submission, inferenceMode: "zdr" })).rejects.toThrow("Start a new chat");
  await until(() => userEvents().length === 2);
  expect(userEvents()).toEqual(["once", "next"]);
});

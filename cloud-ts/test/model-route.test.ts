import { afterAll, beforeAll, expect, test } from "bun:test";
import { join, resolve } from "node:path";
import type { Ext, MachineInfo, ThreadInfo } from "@cloud-ts/protocol";
import { modelRouteExt } from "../apps/machine/src/ext/model-route.ts";
import type { ModelUsageResponse } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_ROUTE_NS, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import { UsageMeter } from "../server/control/src/features/model-route/meter.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The model route against a fake upstream: pass-through streaming, added latency, backpressure,
// cancel, credentials (platform and own), usage, token lease/rotation/revocation, and secrecy.

const PLATFORM_ANTHROPIC = "sk-platform-anthropic-SECRET-1";
const PLATFORM_OPENAI = "sk-platform-openai-SECRET-2";
const OWN_CLAUDE = "own-claude-login-SECRET-3";
const OWN_CHATGPT = "own-chatgpt-login-SECRET-4";
const SECRETS = [PLATFORM_ANTHROPIC, PLATFORM_OPENAI, OWN_CLAUDE, OWN_CHATGPT];

const enc = new TextEncoder();
const sse = (events: object[]) => events.map((e) => `event: ${(e as { type?: string }).type ?? "message"}\ndata: ${JSON.stringify(e)}\n\n`);
const MESSAGE_EVENTS = sse([
  { type: "message_start", message: { id: "msg_1", model: "claude-test-1", usage: { input_tokens: 25, cache_read_input_tokens: 100, cache_creation_input_tokens: 7, output_tokens: 1 } } },
  { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "hello" } },
  { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: " world" } },
  { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 42 } },
  { type: "message_stop" },
]);
const RESPONSES_EVENTS = sse([
  { type: "response.output_text.delta", delta: "hi" },
  { type: "response.completed", response: { id: "resp_1", model: "gpt-test-1", usage: { input_tokens: 50, input_tokens_details: { cached_tokens: 20 }, output_tokens: 9 } } },
]);
const CHAT_CHUNKS = [
  `data: ${JSON.stringify({ object: "chat.completion.chunk", model: "gpt-chat-1", choices: [{ delta: { content: "hi" } }], usage: null })}\n\n`,
  `data: ${JSON.stringify({ object: "chat.completion.chunk", model: "gpt-chat-1", choices: [], usage: { prompt_tokens: 30, completion_tokens: 4, prompt_tokens_details: { cached_tokens: 10 } } })}\n\n`,
  "data: [DONE]\n\n",
];

type Seen = { path: string; search: string; headers: Record<string, string>; body: string };
const seen: Seen[] = [];
const upstreamState = { aborted: 0, produced: 0, warmups: [] as Record<string, string>[] };
const BIG_CHUNK = new Uint8Array(64 * 1024).fill(97);
/** A quarter of it is more than two connections can hold: some computers allow each 64 MB to send and 64 MB to receive. */
const BIG_TOTAL = 4 * 1024 * 1024 * 1024;

function streamOf(chunks: string[], gapMs = 0, signal?: AbortSignal) {
  return new ReadableStream<Uint8Array>({
    async start(c) {
      for (let i = 0; i < chunks.length; i++) {
        if (i && gapMs) await Bun.sleep(gapMs);
        if (signal?.aborted) return;
        c.enqueue(enc.encode(chunks[i]!));
      }
      c.close();
    },
  });
}
/** Sends each event only once the client has read the one before it (`readOne`). */
let readOne = () => {};
function streamInStep(chunks: string[]) {
  let i = 0;
  return new ReadableStream<Uint8Array>({
    start(c) {
      readOne = () => (i < chunks.length ? c.enqueue(enc.encode(chunks[i++]!)) : c.close());
      readOne();
    },
  });
}
const eventStream = { "content-type": "text/event-stream", "request-id": "req_fake", "set-cookie": "upstream=1" };

const upstream = Bun.serve({
  port: 0,
  idleTimeout: 0,
  async fetch(req) {
    const url = new URL(req.url);
    if (req.method === "HEAD") {
      upstreamState.warmups.push(req.headers.toJSON());
      return new Response(null, { status: 404 });
    }
    const scenario = req.headers.get("x-scenario") ?? "";
    if (scenario !== "fast") seen.push({ path: url.pathname, search: url.search, headers: req.headers.toJSON(), body: await req.text() });
    switch (url.pathname) {
      case "/v1/messages": {
        if (scenario === "fast") return new Response(streamOf(MESSAGE_EVENTS.slice(0, 1)), { headers: eventStream });
        if (scenario === "json")
          return Response.json({ type: "message", model: "claude-test-json", content: [{ type: "text", text: "ok" }], usage: { input_tokens: 11, output_tokens: 3 } });
        if (scenario === "error") return Response.json({ type: "error", error: { type: "rate_limit_error", message: "slow down" } }, { status: 429 });
        if (scenario === "silent") return new Response(streamOf([MESSAGE_EVENTS[0]!, MESSAGE_EVENTS.slice(1).join("")], 14_000, req.signal), { headers: eventStream });
        if (scenario === "hang") {
          req.signal.addEventListener("abort", () => upstreamState.aborted++);
          return new Response(new ReadableStream({ start: (c) => c.enqueue(enc.encode(MESSAGE_EVENTS[0]!)) }), { headers: eventStream });
        }
        if (scenario === "big") {
          upstreamState.produced = 0;
          return new Response(
            new ReadableStream<Uint8Array>({
              pull(c) {
                if (upstreamState.produced >= BIG_TOTAL) return c.close();
                upstreamState.produced += BIG_CHUNK.byteLength;
                c.enqueue(BIG_CHUNK);
              },
            }),
            { headers: eventStream },
          );
        }
        if (scenario === "in step") return new Response(streamInStep(MESSAGE_EVENTS), { headers: eventStream });
        return new Response(streamOf(MESSAGE_EVENTS), { headers: eventStream });
      }
      case "/v1/messages/count_tokens":
        return Response.json({ input_tokens: 12 });
      case "/openai/v1/responses":
      case "/chatgpt/responses":
        return new Response(streamOf(RESPONSES_EVENTS), { headers: eventStream });
      case "/openai/v1/chat/completions":
        return new Response(streamOf(CHAT_CHUNKS), { headers: eventStream });
    }
    return new Response("no such fake route", { status: 404 });
  },
});
const UP = `http://127.0.0.1:${upstream.port}`;

// Everything this process prints during the tests, to check no credential is ever logged.
let printed = "";
const realWrite = { out: process.stdout.write.bind(process.stdout), err: process.stderr.write.bind(process.stderr) };
const realConsole = { log: console.log, warn: console.warn, error: console.error };

const dataDir = tempDir("model-route");
const keptState = process.env.FAKE_ACP_STATE;
const mr = modelRoute();
const env: Record<string, string | undefined> = {
  CLOUD_TS_ANTHROPIC_API_KEY: PLATFORM_ANTHROPIC,
  CLOUD_TS_OPENAI_API_KEY: PLATFORM_OPENAI,
  CLOUD_TS_ANTHROPIC_UPSTREAM: UP,
  CLOUD_TS_OPENAI_UPSTREAM: `${UP}/openai/v1`,
  CLOUD_TS_CHATGPT_UPSTREAM: `${UP}/chatgpt`,
  // A call whose own login is not held answers at once here; the wait for it is relink.test.ts's.
  CLOUD_TS_MODEL_LOGIN_WAIT_MS: "0",
};
let app: Awaited<ReturnType<typeof start>>;
let machine: MachineInfo;
let token: string;
let A: string; // the Anthropic base URL a harness gets
let O: string; // the OpenAI base URL a harness gets

beforeAll(async () => {
  for (const k of ["log", "warn", "error"] as const)
    console[k] = (...a: unknown[]) => {
      printed += `${a.map(String).join(" ")}\n`;
      realConsole[k](...a);
    };
  process.stdout.write = ((s: string | Uint8Array, ...r: never[]) => ((printed += String(s)), realWrite.out(s, ...r))) as typeof process.stdout.write;
  process.stderr.write = ((s: string | Uint8Array, ...r: never[]) => ((printed += String(s)), realWrite.err(s, ...r))) as typeof process.stderr.write;
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`; // machines inherit it
  process.env.FAKE_ACP_STATE = join(dataDir, "fake-acp");
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [mr], env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
  A = `${app.url}/v1/model/anthropic`;
  O = `${app.url}/v1/model/openai/v1`;
  machine = app.control.machineInfo(await app.control.createMachine({ size: "sm" }));
  await until(() => app.control.getMachine(machine.id)?.state === "ready");
  token = mr.mint(machine.id);
});
afterAll(() => {
  app.stop();
  upstream.stop(true);
  Object.assign(console, realConsole);
  process.stdout.write = realWrite.out;
  process.stderr.write = realWrite.err;
  if (keptState === undefined) delete process.env.FAKE_ACP_STATE;
  else process.env.FAKE_ACP_STATE = keptState;
  removeDir(dataDir);
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}
const post = (url: string, o: { token?: string; headers?: Record<string, string>; body?: unknown; signal?: AbortSignal } = {}) =>
  fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${o.token ?? token}`, ...o.headers },
    body: JSON.stringify(o.body ?? { model: "m", stream: true }),
    signal: o.signal,
  });
const usage = async (q = "") => (await fetch(`${app.url}/v1/model-route/usage?${q}`).then((r) => r.json())) as ModelUsageResponse;
async function startThread(body: object): Promise<ThreadInfo> {
  const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", machineId: machine.id, prompt: "hi", ...body }) }).then((x) =>
    x.json(),
  )) as { thread: ThreadInfo };
  return until(() => {
    const t = app.control.getThread(r.thread.id)!;
    return (t.marks.turn_end !== undefined || t.status === "error") && t;
  });
}
const pct = (xs: number[], p: number) => [...xs].sort((a, b) => a - b)[Math.min(xs.length - 1, Math.floor(xs.length * p))]!;

test("a request without a valid route token is refused, in the family's error shape", async () => {
  const none = await fetch(`${A}/v1/messages`, { method: "POST", body: "{}" });
  expect(none.status).toBe(401);
  expect(((await none.json()) as { type: string; error: { type: string } }).error.type).toBe("authentication_error");
  expect((await post(`${A}/v1/messages`, { token: "cmr_not-a-token" })).status).toBe(401);
  expect((await post(`${A}/v1/messages`, { token: PLATFORM_ANTHROPIC })).status).toBe(401);
  const oa = await post(`${O}/responses`, { token: "nope" });
  expect(oa.status).toBe(401);
  expect(((await oa.json()) as { error: { code: string } }).error.code).toBe("authentication_error");
  expect(seen).toHaveLength(0);
});

test("the machine gets a base URL and a route token, never a provider key, and its harness env reaches the model", async () => {
  const sh = (cmd: string) => app.control.exec(machine.id, ["/bin/sh", "-c", cmd]);
  const machineEnv = (await sh("env")).stdout;
  expect(machineEnv).toContain(`ANTHROPIC_BASE_URL=${A}`);
  expect(machineEnv).toContain(`OPENAI_BASE_URL=${O}`);
  expect(machineEnv).toMatch(/ANTHROPIC_AUTH_TOKEN=cmr_/);
  expect(machineEnv).toMatch(/OPENAI_API_KEY=cmr_/);
  for (const s of SECRETS) expect(machineEnv).not.toContain(s);

  seen.length = 0;
  const r = await sh(
    `curl -sS -N "$ANTHROPIC_BASE_URL/v1/messages?beta=true" -H "authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" -d '{"model":"m","stream":true}'`,
  );
  expect(r.stdout).toBe(MESSAGE_EVENTS.join(""));
  expect(seen).toHaveLength(1);
  const got = seen[0]!;
  expect(got.search).toBe("?beta=true");
  expect(got.headers["x-api-key"]).toBe(PLATFORM_ANTHROPIC);
  expect(got.headers.authorization).toBeUndefined();
  expect(got.headers["anthropic-version"]).toBe("2023-06-01");
  expect(got.body).toBe('{"model":"m","stream":true}');
  expect(JSON.stringify(got.headers)).not.toContain("cmr_");
});

test("count_tokens passes through and is not counted as usage", async () => {
  const before = (await usage()).totals.requests;
  const r = await post(`${A}/v1/messages/count_tokens`, { body: { model: "m", messages: [] } });
  expect(await r.json()).toEqual({ input_tokens: 12 });
  expect((await usage()).totals.requests).toBe(before);
});

test("events reach the client as the upstream sends them (no buffering), with upstream headers kept", async () => {
  const r = await post(`${A}/v1/messages`, { headers: { "x-scenario": "in step" } });
  expect(r.headers.get("content-type")).toBe("text/event-stream");
  expect(r.headers.get("request-id")).toBe("req_fake");
  expect(r.headers.get("set-cookie")).toBeNull();
  const got: string[] = [];
  const dec = new TextDecoder();
  const reader = r.body!.getReader();
  for (let c = await reader.read(); !c.done; c = await reader.read()) {
    got.push(dec.decode(c.value, { stream: true }));
    readOne(); // a route that held an event back would never be sent the next one
  }
  expect(got).toEqual(MESSAGE_EVENTS);
});

test("added time to first byte through the route is near zero", async () => {
  const direct: number[] = [];
  const routed: number[] = [];
  const ttfb = async (url: string, headers: Record<string, string>) => {
    const t = performance.now();
    const r = await fetch(url, { method: "POST", headers: { "x-scenario": "fast", "content-type": "application/json", ...headers }, body: '{"model":"m","stream":true}' });
    const reader = r.body!.getReader();
    await reader.read();
    const ms = performance.now() - t;
    await reader.cancel();
    return ms;
  };
  const auth = { authorization: `Bearer ${token}` };
  for (let i = 0; i < 30; i++) {
    await ttfb(`${UP}/v1/messages`, {});
    await ttfb(`${A}/v1/messages`, auth);
  }
  for (let i = 0; i < 200; i++) {
    direct.push(await ttfb(`${UP}/v1/messages`, {}));
    routed.push(await ttfb(`${A}/v1/messages`, auth));
  }
  const added50 = pct(routed, 0.5) - pct(direct, 0.5);
  const added95 = pct(routed, 0.95) - pct(direct, 0.95);
  const f = (n: number) => n.toFixed(2);
  realConsole.log(
    `[model-route] TTFB ms, n=200: direct p50 ${f(pct(direct, 0.5))} p95 ${f(pct(direct, 0.95))}; routed p50 ${f(pct(routed, 0.5))} p95 ${f(pct(routed, 0.95))}; added p50 ${f(added50)} p95 ${f(added95)}`,
  );
  // The route's whole added path (token check, credential, one extra local hop) stays well under a few ms.
  expect(added50).toBeLessThan(3);
}, 30_000);

test("a slow reader holds the upstream back (backpressure), and what is read is intact", async () => {
  const ac = new AbortController();
  const r = await post(`${A}/v1/messages`, { headers: { "x-scenario": "big" }, signal: ac.signal });
  const reader = r.body!.getReader();
  const first = await reader.read();
  expect(first.value!.every((b) => b === 97)).toBe(true);
  // Not reading: the upstream must stall once the socket buffers fill, far short of the whole stream. It has stalled
  // when nothing was asked of it for half a second (a loaded computer fills the buffers slowly).
  let stalledAt = -1;
  while (upstreamState.produced !== stalledAt && upstreamState.produced < BIG_TOTAL / 4) {
    stalledAt = upstreamState.produced;
    await Bun.sleep(500);
  }
  expect(upstreamState.produced).toBe(stalledAt);
  expect(stalledAt).toBeLessThan(BIG_TOTAL / 4);
  // Reading again lets it move.
  let got = first.value!.byteLength;
  while (got < 8 * 1024 * 1024 || (upstreamState.produced <= stalledAt && got < stalledAt)) got += (await reader.read()).value!.byteLength;
  await until(() => upstreamState.produced > stalledAt);
  ac.abort();
});

test("a client that goes away cancels the upstream request, and the partial usage is recorded as cancelled", async () => {
  const t = await startThread({});
  const before = upstreamState.aborted;
  const ac = new AbortController();
  const r = await post(`${A}/v1/messages`, { headers: { "x-scenario": "hang" }, signal: ac.signal });
  const reader = r.body!.getReader();
  expect(new TextDecoder().decode((await reader.read()).value)).toBe(MESSAGE_EVENTS[0]!);
  ac.abort();
  await until(() => upstreamState.aborted > before, 2000);
  const row = await until(async () => (await usage(`threadId=${t.id}&rows=5`)).rows!.find((x) => x.outcome === "cancelled"), 2000);
  expect(row).toMatchObject({ outcome: "cancelled", inputTokens: 25, cacheReadTokens: 100, model: "claude-test-1", threadId: t.id });
});

test("usage is recorded per thread and principal from the stream, for each API, and the usage route groups it", async () => {
  const t1 = await startThread({});
  await (await post(`${A}/v1/messages`)).text(); // attributed to the thread that prompted last on the machine
  await (await post(`${A}/v1/messages`, { headers: { "x-scenario": "json" }, body: { model: "m" } })).text();
  const t2 = await startThread({});
  await (await post(`${O}/responses`)).text();
  await (await post(`${O}/chat/completions`)).text();
  await (await post(`${A}/v1/messages`, { headers: { [MODEL_ROUTE_THREAD_HEADER]: t1.id } })).text(); // named thread wins
  const err = await post(`${A}/v1/messages`, { headers: { "x-scenario": "error" } });
  expect(err.status).toBe(429);
  expect(((await err.json()) as { error: { message: string } }).error.message).toBe("slow down");

  const u1 = await usage(`threadId=${t1.id}&rows=10`);
  expect(u1.totals).toEqual({ requests: 3, inputTokens: 25 + 11 + 25, outputTokens: 42 + 3 + 42, cacheReadTokens: 200, cacheWriteTokens: 14 });
  expect(u1.rows!.map((r) => r.model).sort()).toEqual(["claude-test-1", "claude-test-1", "claude-test-json"]);
  expect(u1.rows![0]).toMatchObject({ family: "anthropic", api: "messages", credential: "platform", status: 200, outcome: "ok", userId: "local", teamId: "local", machineId: machine.id });
  expect(u1.rows![0]!.ttfbMs).toBeGreaterThan(0);

  const u2 = await usage(`threadId=${t2.id}&groupBy=model`);
  const by = Object.fromEntries(u2.groups.map((g) => [g.key, g]));
  expect(by["gpt-test-1"]).toMatchObject({ requests: 1, inputTokens: 30, cacheReadTokens: 20, outputTokens: 9 });
  expect(by["gpt-chat-1"]).toMatchObject({ requests: 1, inputTokens: 20, cacheReadTokens: 10, outputTokens: 4 });
  expect(u2.totals.requests).toBe(3); // the 429 is a row too, with no tokens

  const byThread = await usage("groupBy=thread");
  expect(byThread.groups.find((g) => g.key === t1.id)!.requests).toBe(3);
  const byUser = await usage("groupBy=user&userId=local");
  expect(byUser.groups).toHaveLength(1);
  expect(byUser.groups[0]!.key).toBe("local");
  expect((await usage(`since=${Date.now() + 60_000}`)).totals.requests).toBe(0);

  const openai = seen.find((s) => s.path === "/openai/v1/responses")!;
  expect(openai.headers.authorization).toBe(`Bearer ${PLATFORM_OPENAI}`);
});

test("a thread started with the person's own Claude login uses it upstream; the login never reaches the machine or the database", async () => {
  const t = await startThread({ credentials: { env: { ANTHROPIC_AUTH_TOKEN: OWN_CLAUDE } } });
  expect(JSON.stringify(t)).not.toContain(OWN_CLAUDE);
  await expect(app.control.configure(t.id, { model: "particle-ai/particle-1", inferenceMode: "free" })).rejects.toThrow("inference mode");
  expect(app.control.getThread(t.id)?.inferenceMode).toBeUndefined();
  seen.length = 0;
  await (await post(`${A}/v1/messages`, { headers: { "anthropic-beta": "tools-1" } })).text();
  expect(seen[0]!.headers.authorization).toBe(`Bearer ${OWN_CLAUDE}`);
  expect(seen[0]!.headers["x-api-key"]).toBeUndefined();
  expect(seen[0]!.headers["anthropic-beta"]).toBe("tools-1,oauth-2025-04-20");
  expect((await usage(`threadId=${t.id}&rows=1`)).rows![0]!.credential).toBe("own");

  // A family the person gave no login for still uses the platform's.
  await (await post(`${O}/responses`)).text();
  expect(seen[1]!.headers.authorization).toBe(`Bearer ${PLATFORM_OPENAI}`);

  // Expired: refused, with no quiet switch to the platform's key.
  const put = (body: object) => fetch(`${app.url}/v1/model-route/threads/${t.id}/credentials`, { method: "PUT", body: JSON.stringify(body) });
  expect((await put({ env: { ANTHROPIC_AUTH_TOKEN: OWN_CLAUDE }, expiresAt: Date.now() - 1 })).status).toBe(200);
  seen.length = 0;
  const refused = await post(`${A}/v1/messages`);
  expect(refused.status).toBe(401);
  expect(await refused.text()).toContain("expired");
  expect(seen).toHaveLength(0);
  expect((await put({ env: { SOME_OTHER_KEY: "x" } })).status).toBe(400);

  // Refreshed over the live socket (the current Cloud's `agent/credentials.update`).
  const ws = new WebSocket(`${app.url.replace("http", "ws")}/v1/live`);
  const reply = await new Promise<Ext>((res) => {
    ws.onopen = () =>
      ws.send(JSON.stringify({ op: "ext", ns: MODEL_ROUTE_NS, type: "credentials.update", id: "c1", body: { threadId: t.id, env: { CLAUDE_CODE_OAUTH_TOKEN: OWN_CLAUDE }, expiresAt: Date.now() + 60_000 } }));
    ws.onmessage = (e) => res(JSON.parse(e.data as string) as Ext);
  });
  ws.close();
  expect(reply).toMatchObject({ type: "credentials.update.result", id: "c1", body: { ok: true, families: ["anthropic"] } });
  expect((await post(`${A}/v1/messages`)).status).toBe(200);

  // A ChatGPT plan login goes to the plan's upstream with its account header.
  expect((await put({ env: { CMUX_CHATGPT_ACCESS_TOKEN: OWN_CHATGPT, CMUX_CHATGPT_ACCOUNT_ID: "acct_1" } })).status).toBe(200);
  seen.length = 0;
  await (await post(`${O}/responses`)).text();
  expect(seen[0]).toMatchObject({ path: "/chatgpt/responses", headers: { authorization: `Bearer ${OWN_CHATGPT}`, "chatgpt-account-id": "acct_1" } });

  // Removing it returns the thread to the platform's key.
  expect((await fetch(`${app.url}/v1/model-route/threads/${t.id}/credentials`, { method: "DELETE" })).status).toBe(200);
  seen.length = 0;
  await (await post(`${A}/v1/messages`)).text();
  expect(seen[0]!.headers["x-api-key"]).toBe(PLATFORM_ANTHROPIC);

  const machineEnv = (await app.control.exec(machine.id, ["/bin/sh", "-c", "env"])).stdout;
  for (const s of SECRETS) expect(machineEnv).not.toContain(s);
});

test("a token's lease lapses when the machine is not in use and is renewed by thread activity", async () => {
  expect((await post(`${A}/v1/messages`)).status).toBe(200);
  app.sql.run("UPDATE model_route_tokens SET expires_at = ? WHERE machine_id = ?", Date.now() - 1, machine.id);
  const lapsed = await post(`${A}/v1/messages`);
  expect(lapsed.status).toBe(401);
  expect(await lapsed.text()).toContain("expired");
  await startThread({}); // the control plane sees the machine in use again
  expect((await post(`${A}/v1/messages`)).status).toBe(200);
});

test("starting a harness thread opens the upstream connection early, with no credential on that request", async () => {
  const t = await startThread({ agent: "claude", prompt: "hi there" });
  expect(t.status).not.toBe("error");
  const w = await until(() => upstreamState.warmups[0]);
  expect(w.authorization).toBeUndefined();
  expect(w["x-api-key"]).toBeUndefined();
  // The route gave this session no env of its own, so a warm harness stays usable.
  expect(app.store.events(t.id).some((e) => e.ev.t === "error")).toBe(false);
});

test("rotation: the old token stops (after its grace), and the machine's later harness starts get the new one", async () => {
  // What a process started now from the machine agent's env gets. A terminal is started the way a
  // harness is: with a copy of the agent's env as it is at that moment.
  let n = 0;
  const envNow = async (name: string) => {
    const termId = `rot-${++n}`;
    let out = "";
    await app.control.termOpen(machine.id, termId, 200, 24, {
      principal: null,
      send: (m) => {
        if (m.op === "term.data") out += Buffer.from(m.data, "base64").toString();
      },
    });
    app.control.termInput(termId, Buffer.from(`printf 'VAL=%s=END\\n' "$${name}"\n`).toString("base64"));
    const v = await until(() => out.match(/VAL=(cmr_[\w-]+)=END/)?.[1]);
    app.control.termClose(termId);
    return v;
  };
  const oldEnvToken = await envNow("ANTHROPIC_AUTH_TOKEN");

  // With a grace period both work for a while.
  const GRACE = 5000;
  const rotatedAt = Date.now();
  const graced = await fetch(`${app.url}/v1/model-route/machines/${machine.id}/rotate`, { method: "POST", body: JSON.stringify({ graceMs: GRACE }) });
  expect(await graced.json()).toEqual({ ok: true, pushed: true });
  expect((await post(`${A}/v1/messages`, { token: oldEnvToken })).status).toBe(200);
  const fresh = await until(async () => {
    const v = await envNow("ANTHROPIC_AUTH_TOKEN");
    return v !== oldEnvToken && v;
  });
  expect(await envNow("OPENAI_API_KEY")).toBe(fresh);
  expect((await post(`${A}/v1/messages`, { token: fresh })).status).toBe(200);
  await Bun.sleep(Math.max(0, rotatedAt + GRACE + 50 - Date.now()));
  expect((await post(`${A}/v1/messages`, { token: oldEnvToken })).status).toBe(401);
  // Thread activity renews live leases only, never a rotated-out token.
  await startThread({});
  expect((await post(`${A}/v1/messages`, { token: oldEnvToken })).status).toBe(401);
  expect((await post(`${A}/v1/messages`, { token: fresh })).status).toBe(200);

  // Without grace the previous tokens stop at once.
  mr.rotate(machine.id);
  expect((await post(`${A}/v1/messages`, { token: fresh })).status).toBe(401);
  expect((await post(`${A}/v1/messages`, { token })).status).toBe(401);
  token = mr.mint(machine.id);
  expect((await post(`${A}/v1/messages`)).status).toBe(200);
}, 30_000);

test("the machine extension takes only the route's own env names", () => {
  const replies: unknown[] = [];
  const before = process.env.PATH;
  const keep = { a: process.env.ANTHROPIC_AUTH_TOKEN, o: process.env.OPENAI_API_KEY };
  void modelRouteExt.handle(
    { op: "ext", ns: MODEL_ROUTE_NS, type: "env", id: "1", body: { set: { ANTHROPIC_AUTH_TOKEN: "cmr_x", OPENAI_API_KEY: "cmr_x", PATH: "/evil", LD_PRELOAD: "x" } } },
    { reply: (_m: Ext, b: unknown) => replies.push(b) } as never,
  );
  expect(replies).toEqual([{ applied: ["ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY"] }]);
  expect(process.env.ANTHROPIC_AUTH_TOKEN).toBe("cmr_x");
  expect(process.env.PATH).toBe(before);
  expect(process.env.LD_PRELOAD).toBeUndefined();
  for (const [k, v] of [["ANTHROPIC_AUTH_TOKEN", keep.a], ["OPENAI_API_KEY", keep.o]] as const) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
});

test("the meter counts usage across arbitrary chunk boundaries", () => {
  const all = enc.encode(MESSAGE_EVENTS.join(""));
  for (const size of [1, 7, 64, all.length]) {
    const m = new UsageMeter("anthropic", true);
    for (let i = 0; i < all.length; i += size) m.push(all.subarray(i, i + size));
    expect(m.end()).toEqual({ model: "claude-test-1", input: 25, output: 42, cacheRead: 100, cacheWrite: 7 });
  }
  const o = new UsageMeter("openai", true);
  o.push(enc.encode(RESPONSES_EVENTS.join("")));
  expect(o.end()).toEqual({ model: "gpt-test-1", input: 30, output: 9, cacheRead: 20, cacheWrite: 0 });
});

test("a stream that is silent for longer than the server's idle timeout is not cut", async () => {
  const r = await post(`${A}/v1/messages`, { headers: { "x-scenario": "silent" } }); // 14 s between two chunks, past the 10 s default
  expect(await r.text()).toBe(MESSAGE_EVENTS.join(""));
}, 20_000);

test("deleting the machine revokes its tokens", async () => {
  expect((await post(`${A}/v1/messages`)).status).toBe(200);
  await app.control.deleteMachine(machine.id);
  expect((await post(`${A}/v1/messages`)).status).toBe(401);
  expect(app.sql.all("SELECT 1 FROM model_route_tokens WHERE machine_id = ?", machine.id)).toHaveLength(0);
});

test("no credential or route token is stored or printed anywhere", () => {
  app.store.flush();
  let dump = "";
  for (const { name } of app.sql.all<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table'")) dump += JSON.stringify(app.sql.all(`SELECT * FROM ${name}`));
  expect(dump).toContain("claude-test-1"); // the dump really holds the usage rows
  for (const s of [...SECRETS, token]) {
    expect(dump).not.toContain(s);
    expect(printed).not.toContain(s);
  }
  expect(dump).not.toMatch(/cmr_[A-Za-z0-9_-]{20,}/);
  expect(printed).not.toMatch(/cmr_[A-Za-z0-9_-]{20,}/);
});

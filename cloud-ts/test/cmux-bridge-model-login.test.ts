import { afterAll, expect, test } from "bun:test";
import { mkdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { ModelLogins, chatgptAccount, commandLogin, credentialsCommand, daemonLogin, envLogin, firstLogin, loginMayGoTo, loginOf, noCloudConnection, pickConnection } from "../apps/cmux-bridge/src/model-login.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The person's own model login, sent with a Cloud start as the first Cloud sends it from the Mac
// (apps/cmux-bridge/src/model-login.ts). Values here are made up and shaped like none of the real ones.

const CLAUDE = "test-claude-login-value";
const jwt = (claims: object) => `h.${Buffer.from(JSON.stringify(claims)).toString("base64url")}.s`;
const CHATGPT = jwt({ "https://api.openai.com/auth": { chatgpt_account_id: "acct-123" } });

const CONNECTIONS = [
  { id: "cli-login", families: ["claude"], enabled: true, signed_in: true, serves_cloud: false },
  { id: "claude-off", families: ["claude"], enabled: false, signed_in: true, serves_cloud: true },
  { id: "claude-out", families: ["claude"], enabled: true, signed_in: false, serves_cloud: true },
  { id: "claude-a", families: ["claude"], enabled: true, signed_in: true, serves_cloud: true, default_for: [] },
  { id: "claude-b", families: ["claude"], enabled: true, signed_in: true, serves_cloud: true, default_for: ["claude"] },
  { id: "chatgpt", families: ["codex"], enabled: true, signed_in: true, serves_cloud: true },
];

test("a login goes only to https or this computer", () => {
  expect(loginMayGoTo("https://cloud.example.com")).toBe(true);
  expect(loginMayGoTo("http://127.0.0.1:4780")).toBe(true);
  expect(loginMayGoTo("http://localhost:4780")).toBe(true);
  expect(loginMayGoTo("http://cloud.example.com")).toBe(false);
  expect(loginMayGoTo("http://127.0.0.1.example.com")).toBe(false);
  expect(loginMayGoTo("not a url")).toBe(false);
});

test("the connection a Cloud chat starts on: on, signed in, serves Cloud; the family's default first", () => {
  expect(pickConnection(CONNECTIONS, "claude")).toBe("claude-b");
  expect(pickConnection(CONNECTIONS.filter((c) => c.id !== "claude-b"), "claude")).toBe("claude-a");
  expect(pickConnection(CONNECTIONS, "codex")).toBe("chatgpt");
  expect(pickConnection(CONNECTIONS.slice(0, 3), "claude")).toBeUndefined();
  expect(pickConnection(undefined, "claude")).toBeUndefined();
});

test("the bridge skips incompatible Cloud routes before requesting a secret and honors the selected ChatGPT account", async () => {
  const active = { enabled: true, signed_in: true, serves_cloud: true };
  const router = { ...active, id: "router", kind: "api-key", provider: "openrouter", families: ["claude", "codex"], default_for: ["claude", "codex"] };
  const endpoint = { ...active, id: "custom", kind: "endpoint", provider: "anthropic", families: ["claude"] };
  const plan = { ...active, id: "chatgpt", kind: "chatgpt-plan", provider: "openai", families: ["codex"] };
  const selected = { ...plan, id: "chatgpt-2", default_for: ["codex"] };
  const claude = { ...active, id: "token", kind: "claude-token", provider: "anthropic", families: ["claude"] };
  const connections = [router, endpoint, plan, selected, claude];
  const requested: unknown[] = [];
  const source = daemonLogin(async (method, params) => {
    if (method === "_acpmux/connections") return { connections };
    requested.push(params.id);
    return { env: params.id === selected.id ? { CMUX_CHATGPT_ACCESS_TOKEN: CHATGPT } : { ANTHROPIC_AUTH_TOKEN: CLAUDE } };
  });
  expect((await source("codex"))?.connection).toBe(selected.id);
  expect((await source("claude"))?.connection).toBe(claude.id);
  expect(requested).toEqual([selected.id, claude.id]);
  expect(pickConnection([router, endpoint], "claude")).toBeUndefined();
  expect(pickConnection([router, { ...selected, enabled: false }, plan], "codex")).toBe(plan.id);
  expect(pickConnection([router, { ...plan, kind: "api-key" }], "codex")).toBe(plan.id);
  expect(pickConnection([router, { ...claude, kind: "api-key" }], "claude")).toBe(claude.id);
});

test("a daemon's reply becomes what the control plane takes: the agent's names only, seconds to milliseconds", () => {
  expect(loginOf("claude", { family: "claude", kind: "claude-token", env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, expires_at: null })).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
  // A ChatGPT plan token names its account, and says when it ends.
  expect(loginOf("codex", { family: "codex", kind: "chatgpt-plan", env: { CMUX_CHATGPT_ACCESS_TOKEN: CHATGPT }, expires_at: 1_900_000_000 })).toEqual({
    env: { CMUX_CHATGPT_ACCESS_TOKEN: CHATGPT, CMUX_CHATGPT_ACCOUNT_ID: "acct-123" },
    expiresAt: 1_900_000_000_000,
  });
  expect(chatgptAccount("not-a-jwt")).toBeUndefined();
  // Another family's credential, a name the control plane does not take, and an endpoint of its own: nothing is sent.
  expect(loginOf("claude", { env: { OPENAI_API_KEY: "k" } })).toBeUndefined();
  expect(loginOf("claude", { env: { XAI_API_KEY: "k" } })).toBeUndefined();
  expect(loginOf("claude", { env: { ANTHROPIC_API_KEY: "k" }, endpoint: { kind: "anthropic", base_url: "https://x" } })).toBeUndefined();
  expect(loginOf("gemini", { env: { GEMINI_API_KEY: "k" } })).toBeUndefined();
  expect(loginOf("claude", "nonsense")).toBeUndefined();
});

test("the daemon is asked for the list, then for the picked connection's credential, on the chat that asks", async () => {
  const asked: { method: string; params: Json }[] = [];
  const source = daemonLogin(async (method, params) => {
    asked.push({ method, params });
    return method === "_acpmux/connections" ? { connections: CONNECTIONS } : { family: "claude", kind: "claude-token", env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } };
  });
  expect(await source("claude", "opus", "chat-1")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, connection: "claude-b" });
  expect(asked).toEqual([
    { method: "_acpmux/connections", params: { sessionId: "chat-1" } },
    { method: "_acpmux/connections/credential", params: { sessionId: "chat-1", id: "claude-b", model: "opus" } },
  ]);
  // An agent the control plane routes no model for is never asked about.
  asked.length = 0;
  expect(await source("gemini")).toBeUndefined();
  expect(asked).toEqual([]);
});

test("a command prints the login; this process's own environment is the CLI's last source", async () => {
  expect(credentialsCommand('["cmd","--json"]')).toEqual(["cmd", "--json"]);
  expect(credentialsCommand("cmd --json")).toBeUndefined();
  const seen: Record<string, string>[] = [];
  const cmd = commandLogin(["x"], async (_argv, env) => {
    seen.push(env);
    return JSON.stringify({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, expires_at: 10 });
  });
  expect(await cmd("claude", "opus")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, expiresAt: 10_000 });
  expect(seen).toEqual([{ CMUX_CLOUD_V2_AGENT: "claude", CMUX_CLOUD_V2_MODEL: "opus" }]);
  expect(await commandLogin(["x"], async () => undefined)("claude")).toBeUndefined();
  expect(await commandLogin(["x"], async () => "not json")("claude")).toBeUndefined();

  // A login token before a key; another agent's key is not this agent's.
  expect(await envLogin({ ANTHROPIC_API_KEY: "key", CLAUDE_CODE_OAUTH_TOKEN: CLAUDE })("claude")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
  expect(await envLogin({ OPENAI_API_KEY: "key" })("claude")).toBeUndefined();
  expect(await envLogin({ OPENAI_API_KEY: "key" })("codex")).toEqual({ env: { OPENAI_API_KEY: "key" } });

  // A source that refuses is passed over, and its words are the only thing logged.
  const lines: string[] = [];
  const first = firstLogin(
    [
      async () => {
        throw new Error("method not found");
      },
      envLogin({ CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }),
    ],
    (l) => lines.push(l),
  );
  expect(await first("claude")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
  expect(lines.join("\n")).toContain("method not found");
  expect(lines.join("\n")).not.toContain(CLAUDE);
});

test("a chat's login rides with its start, goes again before a later prompt, and never to a plain http host", async () => {
  const puts: { threadId: string; body: Json }[] = [];
  const lines: string[] = [];
  let reads = 0;
  const make = (baseUrl: string) =>
    new ModelLogins({
      source: async () => {
        reads++;
        return { env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, connection: "claude-b" };
      },
      put: async (threadId, body) => void puts.push({ threadId, body: body as unknown as Json }),
      baseUrl,
      log: (l) => lines.push(l),
    });
  const logins = make("https://cloud.example.com");
  expect(await logins.forStart("chat-1", "claude", "opus")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
  logins.started("chat-1", "thr_1");
  expect(await logins.deliver("chat-1", "thr_1", "claude", "opus")).toBe(true);
  expect(puts).toEqual([{ threadId: "thr_1", body: { env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } } }]);
  // Names and the connection are said; the value never is.
  expect(lines.join("\n")).toContain("CLAUDE_CODE_OAUTH_TOKEN");
  expect(lines.join("\n")).toContain("claude-b");
  expect(lines.join("\n")).not.toContain(CLAUDE);
  logins.close();

  // A control plane that is neither https nor this computer is sent nothing, and the source is not even read.
  reads = 0;
  const plain = make("http://cloud.example.com");
  expect(await plain.forStart("chat-2", "claude")).toBeUndefined();
  expect(await plain.deliver("chat-2", "thr_2", "claude")).toBe(false);
  expect(reads).toBe(0);
  expect(puts.length).toBe(1);
  plain.close();
});

test("a failed delivery and a source that never answers do not hold a prompt", async () => {
  const lines: string[] = [];
  const failing = new ModelLogins({
    source: async () => ({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } }),
    put: async () => {
      throw new Error("not found");
    },
    baseUrl: "http://127.0.0.1:1",
    log: (l) => lines.push(l),
  });
  expect(await failing.deliver("chat-1", "thr_1", "claude")).toBe(false);
  expect(lines.join("\n")).not.toContain(CLAUDE);
  failing.close();

  const silent = new ModelLogins({ source: () => new Promise(() => {}), put: async () => {}, baseUrl: "http://127.0.0.1:1", waitMs: 20 });
  expect(await silent.forStart("chat-1", "claude")).toBeUndefined();
  silent.close();
});

test("a token that expires is read again and sent before it runs out", async () => {
  const puts: Json[] = [];
  let life = 60_000;
  const logins = new ModelLogins({
    source: async () => ({ env: { CMUX_CHATGPT_ACCESS_TOKEN: CHATGPT }, expiresAt: Date.now() + life }),
    put: async (_t, body) => void puts.push(body as unknown as Json),
    baseUrl: "http://127.0.0.1:1",
  });
  // The refresh is due at once for a token this near its end: the timer's floor is what is waited for.
  const timers: number[] = [];
  const real = globalThis.setTimeout;
  (globalThis as { setTimeout: unknown }).setTimeout = ((f: () => void, ms: number) => {
    timers.push(ms);
    return real(f, ms >= 30_000 ? 10 : ms);
  }) as typeof setTimeout;
  try {
    expect(await logins.forStart("chat-1", "codex")).toBeDefined();
    logins.started("chat-1", "thr_1");
    life = 3_600_000;
    await new Promise((r) => real(r, 80));
    expect(puts.length).toBeGreaterThanOrEqual(1);
    expect((puts[0]!.env as Json).CMUX_CHATGPT_ACCOUNT_ID).toBeUndefined(); // the source's env is sent as it is
    expect(timers.some((ms) => ms >= 30_000)).toBe(true);
  } finally {
    (globalThis as { setTimeout: unknown }).setTimeout = real;
    logins.close();
  }
});

// ---------- the bridge as cmux's daemon runs it ----------

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-model-login");
mkdirSync(dir, { recursive: true });
afterAll(() => removeDir(dir));

test("the bridge asks its daemon for the login and sends it with the start; a daemon that refuses starts the chat without", async () => {
  for (const daemonAnswers of [true, false]) {
    const starts: Json[] = [];
    const plane = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(req) {
        const url = new URL(req.url);
        if (req.method === "POST" && url.pathname === "/v1/threads") {
          starts.push((await req.json()) as Json);
          return Response.json({ error: "stop here" }, { status: 500 });
        }
        // A route this plane does not have: no JSON body, as the real one answers.
        return new Response("not found", { status: 404 });
      },
    });
    const proc = Bun.spawn(["bun", BRIDGE], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: {
        ...process.env,
        BUN_OPTIONS: "",
        CMUX_CLOUD_V2_URL: `http://127.0.0.1:${plane.port}`,
        CMUX_CLOUD_V2_TOKEN: "tok-test",
        CMUX_CLOUD_V2_AGENT: "claude",
        CMUX_CLOUD_V2_STATE: `${dir}/state-${daemonAnswers}`,
        CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
        CMUX_CLOUD_V2_HOST: "off",
        CMUX_CLOUD_V2_DEBUG: `${dir}/debug-${daemonAnswers}.log`,
        CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
      },
    });
    const peer = new RpcPeer((line) => {
      proc.stdin.write(line);
      proc.stdin.flush();
    });
    const asked: string[] = [];
    peer.onRequest = (method) => {
      asked.push(method);
      if (!daemonAnswers) throw new Error("method not found");
      if (method === "_acpmux/connections") return { connections: CONNECTIONS };
      if (method === "_acpmux/connections/credential") return { family: "claude", kind: "claude-token", env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, expires_at: null };
      throw new Error(`unexpected ${method}`);
    };
    let out = "";
    void (async () => {
      const dec = new TextDecoder();
      const reader = proc.stdout.getReader();
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        const chunk = dec.decode(value, { stream: true });
        out += chunk;
        peer.feed(chunk);
      }
    })();
    let err = "";
    void (async () => {
      err = await new Response(proc.stderr).text();
    })();
    try {
      await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const made = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
      await peer.request("session/prompt", { sessionId: made.sessionId, prompt: [{ type: "text", text: "hi" }] }).catch(() => {});
      expect(starts.length).toBe(1);
      if (daemonAnswers) {
        expect(asked).toEqual(["_acpmux/connections", "_acpmux/connections/credential"]);
        expect(starts[0]!.credentials).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
      } else {
        expect(asked).toEqual(["_acpmux/connections"]);
        expect(starts[0]!.credentials).toBeUndefined();
      }
    } finally {
      proc.kill();
      await proc.exited;
      plane.stop(true);
    }
    // Nothing the bridge said to cmux or logged carries the value: not its stdout, stderr or debug log.
    expect(out).not.toContain(CLAUDE);
    expect(err).not.toContain(CLAUDE);
    const debug = readFileSync(`${dir}/debug-${daemonAnswers}.log`, "utf8");
    expect(debug).toContain("_acpmux/connections");
    expect(debug).not.toContain(CLAUDE);
  }
});

test("a person with only a CLI login: the daemon answers, nothing serves Cloud, and the log says so without a value", async () => {
  // What a daemon lists for an account signed in with `claude` and `codex` alone (connections.rs: a CLI login never serves Cloud).
  const cli = [
    { id: "claude-login", families: ["claude"], enabled: true, signed_in: true, serves_cloud: false, default_for: ["claude"] },
    { id: "codex-login", families: ["codex"], enabled: true, signed_in: true, serves_cloud: false, default_for: ["codex"] },
  ];
  const asked: string[] = [];
  const lines: string[] = [];
  const source = daemonLogin(
    async (method) => {
      asked.push(method);
      return { connections: cli };
    },
    (line) => lines.push(line),
  );
  expect(await source("claude", "opus", "chat-1")).toBeUndefined();
  // The credential is never asked for: there is no connection to name.
  expect(asked).toEqual(["_acpmux/connections"]);
  expect(lines).toEqual(["model login: the daemon listed 2 connection(s), none serves Cloud for claude (claude-login does not serve Cloud)"]);
  expect(noCloudConnection([], "claude")).toBe("model login: the daemon listed 0 connection(s), none serves Cloud for claude");
  expect(noCloudConnection([{ id: "k", families: ["claude"], enabled: false }, { id: "s", families: ["claude"], signed_in: false }], "claude")).toContain("(k off; s signed out)");
  expect(noCloudConnection("junk", "claude")).toContain("listed 0 connection(s)");
});

test("a chat picked onto a model the plan includes runs on the plan: the person's own login is neither read nor sent", async () => {
  const puts: string[] = [];
  const lines: string[] = [];
  let reads = 0;
  const logins = new ModelLogins({
    source: async () => {
      reads++;
      return { env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE }, connection: "claude-b" };
    },
    put: async (threadId) => void puts.push(threadId),
    baseUrl: "https://cloud.example.com",
    log: (l) => lines.push(l),
    included: async (agent, model) => agent === "claude" && model === "particle-ai/particle-1",
  });
  // The person has a Claude login, and picked the included model for this chat: the pick wins.
  expect(await logins.forStart("chat-1", "claude", "particle-ai/particle-1")).toBeUndefined();
  expect(await logins.deliver("chat-1", "thr_1", "claude", "particle-ai/particle-1")).toBe(false);
  expect(reads).toBe(0);
  expect(puts).toEqual([]);
  expect(lines.some((l) => l.includes("a model the plan includes"))).toBe(true);
  expect(lines.join("\n")).not.toContain(CLAUDE);
  // Their next chat on a model of their own login still rides on that login.
  expect(await logins.forStart("chat-2", "claude", "opus")).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: CLAUDE } });
  expect(reads).toBe(1);
  logins.close();
});

import { expect, test as unitTest } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { accountAuth, parseMinted, tokenCommand } from "../apps/cmux-bridge/src/auth.ts";
import { TERM_WIPE, termWipes } from "../apps/cmux-bridge/src/cli.ts";
import { terminalCommand } from "../apps/cmux-bridge/src/config.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";

// The bridge signing in as the cmux account, with no token typed: cmux's daemon gives the bridge
// the command that prints the account's token (`cmux --json auth token`), and a control plane
// that trusts cmux's identity provider (a test JWKS here) takes that JWT as the person.
// Also what the bridge tells cmux about a chat's thread (`_meta["cmux.cloud"]`).

const ISSUER = "https://cmux-api.test/development";
const AUDIENCE = "api";
const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = `/tmp/cloud-ts-bridge-auth-test-${process.pid}`;
const tokenFile = `${dir}/token.json`;

let app: Plane;
let jwks: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");

async function jwt(claims: Record<string, unknown>) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, exp: Math.floor(Date.now() / 1000) + 600, ...claims }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}

/** What `cmux --json auth token` prints for a signed-in account, acting in the person's own team (the bridge names no team for it). */
const printed = (token: string) => JSON.stringify({ access_token: token, expires_in: 600, api_origin: "https://cmux-api.test", team: "team_0123456789abcdef0123" });

beforeAll(async () => {
  mkdirSync(dir, { recursive: true });
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  app = await start({
    port: 0,
    dataDir: `${dir}/control`,
    pool: { sm: 1 },
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: "operator-token",
    env: {
      CLOUD_TS_JWT_ISSUER: ISSUER,
      CLOUD_TS_JWT_AUDIENCE: AUDIENCE,
      CLOUD_TS_JWT_JWKS_URL: `http://127.0.0.1:${jwks.port}/jwks.json`,
      CLOUD_TS_JWT_TEAM_CLAIM: "team",
      CLOUD_TS_SIGNUP: "open",
    },
  });
});
afterAll(() => {
  app.stop();
  jwks.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

type Update = { sessionUpdate: string; content?: { text?: string }; _meta?: Json } & Json;

function bridge(env: Record<string, string>) {
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/state`, ...env },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  const updates: Update[] = [];
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  const text = () =>
    updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
  const open = async () => {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    return (await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] })).sessionId;
  };
  const prompt = (sessionId: string, t: string) => peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: t }] });
  return { peer, updates, text, open, prompt, stop: () => proc.kill() };
}

const mine = async (token: string) =>
  ((await (await fetch(`${app.url}/v1/threads`, { headers: { authorization: `Bearer ${token}` } })).json()) as { threads: { id: string }[] }).threads;

test("the bridge signs in as the cmux account: the token command's JWT, no token in its settings", async () => {
  const token = await jwt({ sub: "cmux-user-1", email: "one@example.com", email_verified: true, name: "One" });
  writeFileSync(tokenFile, printed(token));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    expect((await b.prompt(sessionId, "hello account")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("hello account");
    // The thread is that person's: their JWT lists it, another account's does not.
    expect(await mine(token)).toHaveLength(1);
    expect(await mine(await jwt({ sub: "cmux-user-2", email: "two@example.com", email_verified: true }))).toHaveLength(0);
  } finally {
    b.stop();
  }
});

test("a token the control plane stopped taking is minted again, once, and the call goes through", async () => {
  // The command first prints a token that already ran out (the bridge believes its `expires_in`).
  writeFileSync(tokenFile, printed(await jwt({ sub: "cmux-user-3", email: "three@example.com", email_verified: true, exp: Math.floor(Date.now() / 1000) - 60 })));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    writeFileSync(tokenFile, printed(await jwt({ sub: "cmux-user-3", email: "three@example.com", email_verified: true })));
    expect((await b.prompt(sessionId, "after refresh")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("after refresh");
  } finally {
    b.stop();
  }
});

test("cmux signed out: the chat says to sign in, in words", async () => {
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["false"]) });
  try {
    const sessionId = await b.open();
    // The chat's answer, in words (and `not_signed_in` on the chat for the page's card: plans.test.ts).
    expect((await b.prompt(sessionId, "anyone there")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("Sign in to cmux to use Cloud");
  } finally {
    b.stop();
  }
});

test("an account the control plane does not know is told so, not asked for a token", async () => {
  writeFileSync(tokenFile, "not-a-jwt");
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    expect((await b.prompt(sessionId, "anyone there")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("Cloud did not accept this cmux account");
  } finally {
    b.stop();
  }
});

test("the bridge tells cmux where the chat's thread is: status, machine and its terminal command, never a token", async () => {
  const token = await jwt({ sub: "cmux-user-4", email: "four@example.com", email_verified: true });
  writeFileSync(tokenFile, printed(token));
  const command = JSON.stringify(["cat", tokenFile]);
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: command });
  try {
    const sessionId = await b.open();
    await b.prompt(sessionId, "where are you");
    const read = () => b.updates.filter((u) => u.sessionUpdate === "session_info_update" && u._meta?.["cmux.cloud"]).map((u) => u._meta!["cmux.cloud"] as Json);
    // The machine says `idle` right after the turn's end, which is what ends the prompt: wait for it.
    for (let i = 0; i < 200 && read().at(-1)?.status !== "idle"; i++) await Bun.sleep(25);
    const said = read();
    expect(said.length).toBeGreaterThan(1);
    // The first says Cloud let the start in (its plan gates, before any thread); the next is said as soon as the
    // thread exists (the start card needs it before any reply).
    expect(said[0]).toMatchObject({ backend: "v2", admitted: true, threadId: null, refusal: null });
    expect(said[1]).toMatchObject({ backend: "v2", admitted: true, threadId: expect.stringMatching(/^th_/) });
    const last = said.at(-1)!;
    expect(last.status).toBe("idle");
    expect(last.stage).toBeNull();
    expect(typeof last.machineId).toBe("string");
    expect(last.terminal).toContain(`term --clear --thread ${String(last.threadId)}`);
    expect(last.terminal).toContain("CMUX_CLOUD_V2_TOKEN_COMMAND=");
    expect(JSON.stringify(said)).not.toContain(token);
    expect(said.some((m) => m.status === "running" || m.status === "starting")).toBe(true);
  } finally {
    b.stop();
  }
});

test("the terminal command: where and how to sign in, quoted for a shell, and none for a fixed token", () => {
  expect(terminalCommand({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1", CMUX_CLOUD_V2_TOKEN_COMMAND: `["it's","x"]` }, "/b un")).toBe(
    `env CMUX_CLOUD_V2_URL='http://127.0.0.1:1' CMUX_CLOUD_V2_TOKEN_COMMAND='["it'\\''s","x"]' BUN_OPTIONS= '/b un' '${resolve(import.meta.dir, "../apps/cmux-bridge/src/cli.ts")}' term --clear`,
  );
  expect(terminalCommand({ CMUX_CLOUD_V2_TOKEN: "secret" })).toBeUndefined();
  expect(terminalCommand({ CMUX_CLOUD_V2_TOKEN: "secret", CMUX_CLOUD_V2_TERM_COMMAND: "my-term" })).toBe("my-term");
});

test("token command settings and outputs", () => {
  expect(tokenCommand(`["cmux","--json","auth","token"]`)).toEqual(["cmux", "--json", "auth", "token"]);
  for (const bad of [undefined, "", "cmux auth token", "[]", `["cmux",1]`, `{"a":1}`]) expect(tokenCommand(bad)).toBeUndefined();
  expect(parseMinted(`{"access_token":"a.b.c","expires_in":600}`)).toEqual({ token: "a.b.c", expiresIn: 600 });
  expect(parseMinted("a.b.c\n")).toEqual({ token: "a.b.c" });
  for (const none of [undefined, "", `{"error":"not_signed_in"}`, "{broken", "two words"]) expect(parseMinted(none)).toBeUndefined();
});

test("a fixed token wins and is left alone; a command's token is asked for once while it is good", async () => {
  const fixed = { baseUrl: "http://x", token: "fixed" };
  expect(accountAuth(fixed, ["never"]).byCommand).toBe(false);
  expect(fixed).toEqual({ baseUrl: "http://x", token: "fixed" });

  let runs = 0;
  let clock = 1_000_000;
  const seen: (string | null)[] = [];
  const opts: { baseUrl: string; token?: string; fetch?: typeof fetch } = {
    baseUrl: "http://x",
    fetch: (async (_input: unknown, init?: RequestInit) => {
      seen.push(new Headers(init?.headers).get("authorization"));
      return new Response("{}");
    }) as unknown as typeof fetch,
  };
  const auth = accountAuth(opts, ["mint"], { run: async () => JSON.stringify({ access_token: `t${++runs}`, expires_in: 600 }), now: () => clock });
  await opts.fetch!("http://x/a");
  await opts.fetch!("http://x/b");
  expect(seen).toEqual(["Bearer t1", "Bearer t1"]);
  // A minute before it runs out the next call carries a new one; the live socket reads the same field.
  clock += 541_000;
  await opts.fetch!("http://x/c");
  expect(seen.at(-1)).toBe("Bearer t2");
  expect(opts.token).toBe("t2");
  auth.close();
});

test("a seed token (what `cmux move` minted while it started the bridge) signs the first call: no mint until it runs out or is refused", async () => {
  let runs = 0;
  let clock = 1_000_000;
  let refuse = false;
  const seen: (string | null)[] = [];
  const opts: { baseUrl: string; token?: string; team?: string; fetch?: typeof fetch } = {
    baseUrl: "http://x",
    fetch: (async (_input: unknown, init?: RequestInit) => {
      seen.push(new Headers(init?.headers).get("authorization"));
      return new Response("{}", { status: refuse && seen.length === 3 ? 401 : 200 });
    }) as unknown as typeof fetch,
  };
  const seed = parseMinted(JSON.stringify({ access_token: "seed", expires_in: 600, team: "team_0123456789abcdef0123" }));
  const auth = accountAuth(opts, ["mint"], { run: async () => JSON.stringify({ access_token: `t${++runs}`, expires_in: 600 }), now: () => clock, seed: seed! });
  expect(opts.token).toBe("seed");
  await opts.fetch!("http://x/a");
  expect(seen).toEqual(["Bearer seed"]);
  expect(runs).toBe(0);
  clock += 541_000;
  await opts.fetch!("http://x/b");
  expect(seen.at(-1)).toBe("Bearer t1");
  refuse = true;
  await opts.fetch!("http://x/c");
  expect(seen.slice(2)).toEqual(["Bearer t1", "Bearer t2"]);
  auth.close();
});

unitTest("a scoped token is minted and renewed only for the selected team", async () => {
  const team = "team_0123456789abcdef0123";
  const otherTeam = "team_123456789abcdef01234";
  const command = ["cmux", "--json", "auth", "token"];
  const mints: string[][] = [];
  const seen: (string | null)[] = [];
  let clock = 1_000_000;
  let mintedTeam = team;
  const opts: { baseUrl: string; token?: string; team?: string; fetch?: typeof fetch } = {
    baseUrl: "http://x",
    team: otherTeam,
    fetch: (async (_input: unknown, init?: RequestInit) => {
      seen.push(new Headers(init?.headers).get("authorization"));
      return new Response("{}");
    }) as unknown as typeof fetch,
  };
  const auth = accountAuth(opts, command, {
    team,
    now: () => clock,
    run: async (argv) => {
      mints.push(argv);
      return JSON.stringify({ access_token: `scoped${mints.length}`, expires_in: 600, team: mintedTeam });
    },
  });
  try {
    expect(await auth.ready(0)).toBe(true);
    expect(opts.team).toBe(team);
    await opts.fetch!("http://x/a");
    clock += 541_000;
    await opts.fetch!("http://x/b");
    clock += 541_000;
    mintedTeam = otherTeam;
    expect((await opts.fetch!("http://x/c")).status).toBe(401);
    expect(auth.signedOut).toBe(true);
    expect(opts.token).toBeUndefined();
    expect(seen).toEqual(["Bearer scoped1", "Bearer scoped2"]);
    expect(mints).toEqual(Array.from({ length: 3 }, () => [...command, "--team", team]));
  } finally {
    auth.close();
  }
});

test("a chat's terminal wipes the tab before the machine's first output, and only on a terminal", () => {
  // The command a chat's Terminal button types asks for it; one typed by hand does not.
  expect(terminalCommand({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1", CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/b", true)).toEndWith(" term --clear");
  expect(termWipes({ clear: true, thread: "th_1" }, true)).toBe(true);
  expect(termWipes({ clear: true, thread: "th_1" }, false)).toBe(false); // piped output stays byte-exact
  expect(termWipes({ thread: "th_1" }, true)).toBe(false);
  expect(TERM_WIPE).toBe("\x1b[H\x1b[2J\x1b[3J"); // home, screen, scrollback
});

test("the move commands sign in as the bridge does: by the account's token command when no token is set", async () => {
  const { moveClient } = await import("../apps/cmux-bridge/src/cli-moves");
  const seen: Array<string | null> = [];
  const server = Bun.serve({ port: 0, fetch: (req) => (seen.push(req.headers.get("authorization")), Response.json({ ok: true })) });
  try {
    const url = `http://127.0.0.1:${server.port}`;
    const command = JSON.stringify(["sh", "-c", `printf '{"token":"minted-by-command"}'`]);
    await moveClient({ CMUX_CLOUD_V2_URL: url, CMUX_CLOUD_V2_TOKEN_COMMAND: command }).call("GET", "/v1/machines");
    await moveClient({ CMUX_CLOUD_V2_URL: url, CMUX_CLOUD_V2_TOKEN: "fixed", CMUX_CLOUD_V2_TOKEN_COMMAND: command }).call("GET", "/v1/machines");
    expect(seen).toEqual(["Bearer minted-by-command", "Bearer fixed"]);
  } finally {
    server.stop(true);
  }
});

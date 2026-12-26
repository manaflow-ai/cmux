import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { CloudClient, liveUrl } from "@cloud-ts/client";
import { accountAuth, parseMinted, teamToSend } from "../apps/cmux-bridge/src/auth.ts";
import { buildSpace, terminalCommand } from "../apps/cmux-bridge/src/config.ts";
import { gateCode, gateRefusal } from "../apps/cmux-bridge/src/refusals.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";

// The bridge against the hosted backend, which verifies the bearer itself: what the bridge sends
// (the account's token, the team for a shared team, a dev build's space; the same three in a
// socket's query) and how the backend's refusal codes reach the page as the codes its card knows.
// The backend here is a stand-in that answers as the hosted one does.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = `/tmp/cloud-ts-bridge-hosted-test-${process.pid}`;
const tokenFile = `${dir}/token.json`;

type Seen = { method: string; path: string; authorization: string | null; team: string | null; space: string | null };
let backend: ReturnType<typeof Bun.serve>;
const seen: Seen[] = [];
/** What the stand-in answers `POST /v1/plan/admit` with: a status and a body. */
let admit: { status: number; body: unknown } = { status: 200, body: { ok: true } };

beforeAll(() => {
  mkdirSync(dir, { recursive: true });
  backend = Bun.serve({
    port: 0,
    fetch: (req) => {
      const url = new URL(req.url);
      seen.push({ method: req.method, path: url.pathname, authorization: req.headers.get("authorization"), team: req.headers.get("x-cmux-team"), space: req.headers.get("x-cmux-build-space") });
      if (url.pathname === "/v1/plan/admit") return Response.json(admit.body, { status: admit.status });
      if (url.pathname === "/v1/harnesses") return Response.json({ harnesses: [] });
      return Response.json({ error: "not here" }, { status: 404 });
    },
  });
});
afterAll(() => {
  backend.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

type Update = { sessionUpdate: string; content?: { text?: string }; _meta?: Json } & Json;
function bridge(env: Record<string, string>) {
  // No space unless the test names one: a blank value is refused, as a malformed one is.
  const { CMUX_BUILD_SPACE: _space, CMUX_MOBILE_BUILD_SPACE: _mobile, ...inherited } = process.env;
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
    env: { ...inherited, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: `http://127.0.0.1:${backend.port}`, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_TEAM: "", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/state`, ...env },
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
  const open = async () => {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    return (await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] })).sessionId;
  };
  const prompt = (sessionId: string, t: string) => peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: t }] });
  const text = () =>
    updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
  const refusal = () =>
    updates
      .filter((u) => u.sessionUpdate === "session_info_update")
      .map((u) => (u._meta?.["cmux.cloud"] as Json | undefined)?.refusal as { code: string; message: string } | null | undefined)
      .filter(Boolean)
      .at(-1);
  return { open, prompt, text, refusal, exited: proc.exited, stop: () => proc.kill() };
}

const printed = (o: Record<string, unknown>) => JSON.stringify({ access_token: "acct.jwt.one", expires_in: 600, api_origin: "https://cmux-api.test", ...o });

test("the token command's team is read, and only a shared team is named", () => {
  expect(parseMinted(printed({ team: "team_shared" }))).toEqual({ token: "acct.jwt.one", expiresIn: 600, team: "team_shared", apiOrigin: "https://cmux-api.test" });
  expect(parseMinted(printed({}))).toEqual({ token: "acct.jwt.one", expiresIn: 600, apiOrigin: "https://cmux-api.test" });
  expect(teamToSend("team_shared")).toBe("team_shared");
  // A person's own team is the token's own: nothing is sent for it.
  expect(teamToSend("team_0123456789abcdef0123")).toBeUndefined();
  expect(teamToSend(undefined)).toBeUndefined();
  // Never a value that could split a header or a query.
  expect(teamToSend("team\r\nx-evil: 1")).toBeUndefined();
});

test("the team follows the app's token; a team set outright stays", async () => {
  let out = printed({ team: "team_shared" });
  const opts: { baseUrl: string; token?: string; team?: string; fetch?: typeof fetch } = { baseUrl: "http://x", fetch: (async () => Response.json({})) as unknown as typeof fetch };
  const auth = accountAuth(opts, ["cmux", "--json", "auth", "token"], { run: async () => out, now: () => 0 });
  await opts.fetch!("http://x/v1/threads");
  expect(opts.team).toBe("team_shared");
  auth.close();
  // The person switched to their own team in the app: the next token names none.
  out = printed({ team: "team_0123456789abcdef0123" });
  const again: typeof opts = { baseUrl: "http://x", fetch: (async () => Response.json({})) as unknown as typeof fetch };
  const second = accountAuth(again, ["cmux"], { run: async () => out, now: () => 0 });
  await again.fetch!("http://x/v1/threads");
  expect(again.team).toBeUndefined();
  second.close();
  const fixed: typeof opts = { baseUrl: "http://x", team: "team_pinned", fetch: (async () => Response.json({})) as unknown as typeof fetch };
  const third = accountAuth(fixed, ["cmux"], { run: async () => printed({ team: "team_shared" }), now: () => 0 });
  await fixed.fetch!("http://x/v1/threads");
  expect(fixed.team).toBe("team_pinned");
  third.close();
});

test("a dev build's space: sent as given, none for nightly, and a malformed one stops the bridge", () => {
  expect(buildSpace({})).toBeUndefined();
  expect(buildSpace({ CMUX_BUILD_SPACE: "dev:cloud-v2-v7" })).toBe("dev:cloud-v2-v7");
  expect(buildSpace({ CMUX_MOBILE_BUILD_SPACE: "dev:a" })).toBe("dev:a");
  for (const bad of ["", "nightly", "dev:", "dev:-a", "dev:A", "dev:a b"]) expect(() => buildSpace({ CMUX_BUILD_SPACE: bad })).toThrow("not a build space");
  // The terminal a chat opens signs in the same way, in the same space.
  const term = terminalCommand({ CMUX_CLOUD_V2_URL: "https://cloud.test", CMUX_CLOUD_V2_TOKEN_COMMAND: '["cmux","--json","auth","token"]', CMUX_BUILD_SPACE: "dev:cloud-v2-v7" }, "/bin/bridge", true);
  expect(term).toContain("CMUX_BUILD_SPACE='dev:cloud-v2-v7'");
});

test("every request carries the bearer, the team and the space; a socket carries them in its query", async () => {
  seen.length = 0;
  const client = new CloudClient({ baseUrl: `http://127.0.0.1:${backend.port}`, token: "acct.jwt.one", team: "team_shared", space: "dev:cloud-v2-v7" });
  await client.call("POST", "/v1/plan/admit", { size: "sm" });
  await client.raw("GET", "/v1/harnesses");
  for (const s of seen) expect(s).toMatchObject({ authorization: "Bearer acct.jwt.one", team: "team_shared", space: "dev:cloud-v2-v7" });
  expect(seen).toHaveLength(2);
  const u = liveUrl(client.o);
  expect(u.protocol).toBe("ws:");
  expect(u.pathname).toBe("/v1/live");
  expect(Object.fromEntries(u.searchParams)).toEqual({ token: "acct.jwt.one", team: "team_shared", space: "dev:cloud-v2-v7" });
  // Nightly, the person's own team: the token alone.
  expect([...liveUrl({ baseUrl: "https://cloud.test", token: "t" }).searchParams.keys()]).toEqual(["token"]);
});

test("the bridge sends what the hosted backend verifies: the account's token, the shared team, the dev build's space", async () => {
  seen.length = 0;
  admit = { status: 401, body: { error: "sign in", code: "auth.required" } };
  writeFileSync(tokenFile, printed({ team: "team_shared" }));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]), CMUX_BUILD_SPACE: "dev:cloud-v2-v7" });
  try {
    const sessionId = await b.open();
    await b.prompt(sessionId, "hello");
    const asked = seen.filter((s) => s.path === "/v1/plan/admit");
    expect(asked.length).toBeGreaterThan(0);
    for (const s of asked) expect(s).toMatchObject({ authorization: "Bearer acct.jwt.one", team: "team_shared", space: "dev:cloud-v2-v7" });
  } finally {
    b.stop();
  }
}, 30_000);

test("a bridge given a malformed build space does not start", async () => {
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]), CMUX_BUILD_SPACE: "nightly" });
  expect(await b.exited).not.toBe(0);
}, 30_000);

test("the hosted backend's codes are the card's codes", () => {
  expect(gateCode("auth.required")).toBe("not_signed_in");
  expect(gateCode("auth.sso_required")).toBe("not_signed_in");
  expect(gateCode("team.not_member")).toBe("cloud_team_switching");
  expect(gateCode("owner.unreachable")).toBe("cloud_plan_unavailable");
  expect(gateCode("cloud.plan.required")).toBe("cloud_plan_required");
  expect(gateCode("cloud.size.locked")).toBe("cloud_size_locked");
  // A dev build's space problem has no card of its own: its code and words pass as they are.
  expect(gateCode("build_space.invalid")).toBe("build_space.invalid");
  expect(gateCode("build_space.forbidden")).toBe("build_space.forbidden");
  // The local plane's codes are the card's already.
  expect(gateCode("cloud_plan_required")).toBe("cloud_plan_required");
  expect(gateRefusal({ code: "cloud.size.locked", message: "too big", details: { needed: "xl" } })).toEqual({ code: "cloud_size_locked", message: "too big", details: { needed: "xl" } });
});

test.each([
  [401, "auth.required", "sign in", "not_signed_in", "Cloud did not accept this cmux account"],
  [403, "auth.sso_required", "Your team requires single sign-on. Sign in again.", "not_signed_in", "requires single sign-on"],
  [403, "team.not_member", "You are not a member of this team.", "cloud_team_switching", "not a member"],
  [503, "owner.unreachable", "Cloud could not reach this account. Try again.", "cloud_plan_unavailable", "could not reach"],
  [403, "build_space.forbidden", "This dev build's space is not yours.", "build_space.forbidden", "space is not yours"],
  [402, "cloud.plan.required", "This account has no plan with Cloud machines.", "cloud_plan_required", "no plan"],
])("a %i %s reaches the page as its card's code, in words on the chat", async (status, code, error, card, words) => {
  admit = { status, body: { error, code } };
  writeFileSync(tokenFile, printed({ team: "team_shared" }));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    expect((await b.prompt(sessionId, "hello")).stopReason).toBe("end_turn");
    expect(b.refusal()?.code).toBe(card);
    expect(b.text()).toContain(words);
  } finally {
    b.stop();
  }
}, 30_000);

test("a model login nobody sent again is Set up Cloud for the chat's agent", () => {
  expect(gateCode("cloud_model_login_needed")).toBe("cloud_setup_required");
  // The model route names its API family: the card names the agent that signs in to it.
  expect(gateRefusal({ code: "cloud_model_login_needed", message: "no login", details: { family: "anthropic", reason: "missing" } })).toEqual({
    code: "cloud_setup_required",
    message: "Cloud lost your Claude sign-in while this was running, so the work stopped. Your message is still here.",
    details: { family: "claude", reason: "missing" },
  });
  expect(gateRefusal({ code: "cloud_model_login_needed", message: "no login", details: { family: "openai" } }).details).toEqual({ family: "codex" });
  // The login was held and is not any more: the words say so, for a key as for a sign-in.
  expect(gateRefusal({ code: "cloud_model_login_needed", message: "no login", details: { family: "openai", reason: "missing" } }).message).toBe(
    "Cloud lost your OpenAI key while this was running, so the work stopped. Your message is still here.",
  );
  expect(gateRefusal({ code: "cloud_model_login_needed", message: "expired", details: { family: "anthropic", reason: "expired" } }).message).toBe("expired");
  // No family said: the chat's own agent.
  expect(gateRefusal({ code: "cloud_model_login_needed", message: "no login" }, "codex")).toEqual({ code: "cloud_setup_required", message: "no login", details: { family: "codex" } });
  // A refusal that already names the agent keeps it.
  expect(gateRefusal({ code: "cloud_setup_required", message: "m", details: { family: "claude" } }, "codex").details).toEqual({ family: "claude" });
  // A start that could not finish keeps its own code: the card's plain failure with Retry.
  expect(gateRefusal({ code: "cloud_start_failed", message: "the start was lost" }, "claude")).toEqual({ code: "cloud_start_failed", message: "the start was lost" });
});

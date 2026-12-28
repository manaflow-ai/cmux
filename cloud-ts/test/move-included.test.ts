// A chat moved to Cloud with no model login of its own, and what it runs on.
import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { newId } from "@cloud-ts/protocol";
import { MODEL_ROUTE_ACCOUNT_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { moveToCloud, readyForMove } from "../packages/client/src/move.ts";
import { Ops } from "../packages/client/src/ops.ts";
import { setIncludedVouch } from "../server/control/src/features/model-route/upstream.ts";
import { start } from "../server/control/src/main.ts";

const ISSUER = "https://cmux-api.test/development";
const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-move-included-")));
const localHome = join(tmp, "home");
let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;
const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");
async function jwt(claims: Record<string, unknown>) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: "api", exp: Math.floor(Date.now() / 1000) + 600, ...claims }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}
const calls: string[] = [];
let modelCalls = 0;
let refused = "";
const router = Bun.serve({
  port: 0,
  async fetch(req) {
    if (req.method === "POST") modelCalls++;
    const auth = req.headers.get("authorization")?.slice(7) ?? "";
    calls.push(auth === "vouched" ? "vouched" : auth === refused ? "refused" : "account");
    if (auth === refused) return Response.json({ error: { code: "auth.required", message: "a cmux access token is required" } }, { status: 401 });
    if (req.method === "GET") {
      const models = [{ id: "particle-ai/particle-1", name: "Particle-1", via: "Particle", zdr: true }];
      if (new URL(req.url).pathname.endsWith("/retention")) return Response.json({ available: false, models: [] });
      return Response.json({
        state: "included", models, default_model: models[0]!.id,
        ...(auth === "trial-owner" ? { plan: "free", zdr_trial: { limit: 5, used: 0, remaining: 5 } } : { plan: "next_pro" }),
      });
    }
    return Response.json({ type: "message", model: "m", content: [{ type: "text", text: "ok" }], usage: { input_tokens: 3, output_tokens: 2 } });
  },
});
const env: Record<string, string | undefined> = {
  CLOUD_TS_JWT_ISSUER: ISSUER,
  CLOUD_TS_JWT_AUDIENCE: "api",
  CLOUD_TS_JWT_TEAM_CLAIM: "team",
  CLOUD_TS_SIGNUP: "open",
  CLOUD_TS_INCLUDED_UPSTREAM: `http://127.0.0.1:${router.port}/v1/inference`,
};

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  env.CLOUD_TS_JWT_JWKS_URL = `http://127.0.0.1:${jwks.port}/jwks.json`;
  app = await start({ port: 0, dataDir: join(tmp, "data"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "operator-token", env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
});
afterAll(() => {
  setIncludedVouch(undefined);
  app.stop();
  jwks.stop(true);
  router.stop(true);
  rmSync(tmp, { recursive: true, force: true });
});

const turnOf = async (c: CloudClient, id: string) => {
  // A refused turn's error is on the chat a moment before the turn is over; a prompt sent in between would wait behind it.
  while (app.control.getThread(id)?.status === "working") await Bun.sleep(5);
  calls.length = 0;
  const r = (await new Ops(c).chatSend({ thread: id, text: "model", wait: true, timeout_s: 15 })) as { state?: string; reply?: string };
  return { state: r.state, reply: r.reply, calls: [...calls] };
};
const events = (id: string) => app.store.events(id).map((e) => e.ev);
async function moved(client: CloudClient, name: string) {
  const cwd = join(tmp, name);
  mkdirSync(cwd, { recursive: true });
  writeFileSync(join(cwd, "a.txt"), "a\n");
  for (const args of [["init", "-q", "-b", "main"], ["add", "-A"], ["-c", "user.name=me", "-c", "user.email=me@example.invalid", "commit", "-q", "-m", "first"]]) spawnSync("git", args, { cwd });
  const host = new AcpHost("claude", join(localHome, "chats"), { ...process.env, CLOUD_TS_HOME: localHome });
  const { session } = await host.start({ sessionId: newId("s"), cwd }, () => {});
  await session.prompt("hello from here");
  const chat = { cwd, agent: "claude" as const, agentSessionId: session.agentSessionId!, title: name, home: localHome, hostId: "mac-1" };
  session.close();
  const ready = await readyForMove(client, chat);
  return (await moveToCloud(client, chat, { machineId: ready.machineId })).thread!.id;
}


/** A moved chat whose person has no model login of their own, and one model call its harness makes with its own route. */
async function movedTurn(sub: string, account?: string) {
  const client = new CloudClient({ baseUrl: app.url, token: await jwt({ sub, email: `${sub}@example.com`, email_verified: true }) });
  if (account) await client.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: account });
  const ops = new Ops(client);
  const id = await moved(client, sub);
  calls.length = 0;
  const { state, reply, error } = (await ops.chatSend({ thread: id, text: "model", wait: true, timeout_s: 15 })) as { state?: string; reply?: string; error?: string };
  const used = ((await ops.modelUsage({ thread: id, rows: true })) as { rows?: { credential: string; status: number }[] }).rows ?? [];
  return { id, state, reply, error, used: used.map((u) => [u.credential, u.status]) };
}

test("a moved chat with no login of its own runs on the plan's included models", async () => {
  setIncludedVouch(async () => "vouched");
  const t = await movedTurn("person-plain");
  expect(t).toMatchObject({ state: "ended", reply: "ok", used: [["included", 200]] });
});

test("a moved chat that starts using a free ZDR trial cannot go back through a client that drops its route", async () => {
  setIncludedVouch(async () => "trial-owner");
  const client = new CloudClient({ baseUrl: app.url, token: await jwt({ sub: "trial-owner" }) });
  const id = await moved(client, "trial-owner");
  expect((await client.thread(id)).inferenceMode).toBeUndefined();
  expect(await turnOf(client, id)).toMatchObject({ state: "ended", reply: "ok" });
  expect((await client.thread(id)).inferenceMode).toBe("free_zdr");
  await expect(client.call("POST", `/v1/move/chats/${id}/back/begin`, { interrupt: true })).rejects.toThrow("Start a new chat");
});

test("an account token the router refuses: the host's word serves the chat", async () => {
  setIncludedVouch(async () => "vouched");
  refused = await jwt({ sub: "person-revoked", old: true });
  const t = await movedTurn("person-revoked", refused);
  expect(t).toMatchObject({ state: "ended", reply: "ok", used: [["included", 200]] });
  expect(calls.at(-1)).toBe("vouched");
});

test("the owner of a machine never pays for another person whose sign-in was refused", async () => {
  // Two people of one team: Ada's machine, and a chat Ben started on it.
  const as = async (sub: string) => new CloudClient({ baseUrl: app.url, token: await jwt({ sub, email: `${sub}@example.com`, email_verified: true, team: "team-two" }) });
  const [ada, ben] = [await as("ada"), await as("ben")];
  const vouchedFor: string[] = [];
  setIncludedVouch(async (machineId) => (vouchedFor.push(machineId), "vouched"));
  const machine = await ada.createMachine("sm");
  const chat = (c: CloudClient) => c.createThread({ agent: "claude", machineId: machine.id } as never);
  refused = await jwt({ sub: "ben", old: true });
  await ben.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: refused });
  const his = await chat(ben);
  // Twice: with the refused token gone, nobody's word takes its place on the next call either.
  for (let i = 0; i < 2; i++) {
    const t = await turnOf(ben, his.id);
    expect(t.state).toBe("failed");
    expect(t.calls).not.toContain("vouched");
  }
  expect(vouchedFor).toEqual([]);
  const said = events(his.id).find((e) => e.t === "error") as { code?: string; details?: unknown } | undefined;
  expect([said?.code, said?.details]).toEqual(["auth.required", { reason: "token_refused" }]);
  // What Ben reads of the plan and the credits is not Ada's either.
  await ben.call("GET", "/v1/model-route/included").catch(() => {});
  expect(vouchedFor).toEqual([]);
  // Ada's own chat on the same machine, her token refused too: her plan serves her.
  refused = await jwt({ sub: "ada", old: true });
  await ada.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: refused });
  const hers = await turnOf(ada, (await chat(ada)).id);
  expect(hers).toMatchObject({ state: "ended", reply: "ok" });
  expect(hers.calls.at(-1)).toBe("vouched");

  // Refused on her own machine, Ada is not served on Ben's machine by his word: not though no token is held for her
  // any more, and not when the refused one is handed over again.
  const bens = await ben.createMachine("sm");
  const guest = await ada.createThread({ agent: "claude", machineId: bens.id } as never);
  vouchedFor.length = 0;
  for (const again of [false, true]) {
    if (again) await ada.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: refused });
    const t = await turnOf(ada, guest.id);
    expect(t.state).toBe("failed");
    expect(t.calls).not.toContain("vouched");
    expect(vouchedFor).toEqual([]);
  }
  const why = events(guest.id).find((e) => e.t === "error") as { code?: string; details?: unknown } | undefined;
  expect([why?.code, why?.details]).toEqual(["auth.required", { reason: "token_refused" }]);
  // A new token clears the mark: it serves her there.
  await ada.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: await jwt({ sub: "ada", fresh: true }) });
  expect(await turnOf(ada, guest.id)).toMatchObject({ state: "ended", reply: "ok" });
});

test("the log says in one fixed word whose plan paid an included call", async () => {
  setIncludedVouch(async () => "vouched");
  const [cal, dee] = await Promise.all(["cal", "dee"].map(async (sub) => new CloudClient({ baseUrl: app.url, token: await jwt({ sub, team: "team-three" }) })));
  const log = spyOn(console, "log").mockImplementation(() => {});
  try {
    const paid = async (client: CloudClient, machineId: string) => {
      const t = await client.createThread({ agent: "claude", machineId } as never);
      log.mockClear();
      expect(await turnOf(client, t.id)).toMatchObject({ state: "ended", reply: "ok" });
      return log.mock.calls.map((c) => String(c[0])).filter((l) => l.startsWith("model route: included call"));
    };
    const cals = await cal!.createMachine("sm");
    // No token held: on her own machine Cal pays, and for Dee's chat there Cal pays too.
    expect(await paid(cal!, cals.id)).toEqual(["model route: included call paid by: own"]);
    expect(await paid(dee!, cals.id)).toEqual(["model route: included call paid by: owner's"]);
    // With Dee's own sign-in held, Dee pays.
    await dee!.call("PUT", "/v1/model-route/account", undefined, { [MODEL_ROUTE_ACCOUNT_HEADER]: await jwt({ sub: "dee" }) });
    expect(await paid(dee!, cals.id)).toEqual(["model route: included call paid by: own"]);
  } finally {
    log.mockRestore();
  }
});

for (const [name, sub, held, reason] of [
  ["nobody vouches for", "person-out", false, "no_vouch"],
  ["the router refuses, with nobody to vouch,", "person-both", true, "token_refused"],
] as const)
  test(`a chat ${name} says to sign in, with the sign-in card's code`, async () => {
    setIncludedVouch(async () => undefined);
    refused = await jwt({ sub, old: true });
    const before = modelCalls;
    const t = await movedTurn(sub, held ? refused : undefined);
    expect(t.state).toBe("failed");
    expect(modelCalls).toBe(before); // a refused catalog is enough: the prompt stays here
    const first = events(t.id).find((e) => e.t === "error") as { code?: string; message?: string; details?: unknown } | undefined;
    expect(first?.message).toContain("sign in to continue");
    expect([first?.code, first?.details]).toEqual(["auth.required", { reason }]);
  });

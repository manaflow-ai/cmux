import { afterAll, beforeAll, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { folderStart, serveRegisteredProjections, stopProjections } from "../apps/cmux-bridge/src/folders.ts";
import { GithubLogin } from "../apps/cmux-bridge/src/github.ts";
import { HARNESSES_KEPT_MS, keepHarnesses, keptHarnesses } from "../apps/cmux-bridge/src/harness-cache.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { timing } from "../apps/cmux-bridge/src/timing.ts";
import { CloudClient } from "@cloud-ts/client";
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

type Call = { at: number; path: string; body?: Json; authorization: string | null; team: string | null };
let server: ReturnType<typeof Bun.serve>;
let calls: Call[] = [];
let sockets = 0;
type SocketAuth = { token: string | null; team: string | null };
const socketAuth: SocketAuth[] = [];
const projectionRegistrations: (SocketAuth & { id: string })[] = [];
const scopedThreads = new Map<string, Json>();
let liveEvents: (Json | ((thread: string) => Json))[] = [];
let admitAnswer: () => Response = () => Response.json({ ok: true });
let harnessDelay = SLOW;
let harnessesAnswered = 0;
/** What the plan's answer waits for, when a test sets it. */
let admitGate: (() => Promise<void>) | undefined;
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
  server = Bun.serve<SocketAuth>({
    port: 0,
    async fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/live") {
        sockets++;
        const auth = { token: url.searchParams.get("token"), team: url.searchParams.get("team") };
        socketAuth.push(auth);
        return srv.upgrade(req, { data: auth }) ? undefined : new Response("no", { status: 400 });
      }
      const body = req.method === "GET" ? undefined : ((await req.json().catch(() => ({}))) as Json);
      const team = req.headers.get("x-cmux-team");
      calls.push({ at: performance.now(), path: `${req.method} ${url.pathname}`, body, authorization: req.headers.get("authorization"), team });
      if (url.pathname === "/v1/harnesses") {
        await sleep(harnessDelay);
        harnessesAnswered++;
        return Response.json({ harnesses: HARNESSES });
      }
      if (url.pathname === "/v1/plan/admit") {
        await (admitGate?.() ?? sleep(SLOW));
        return admitAnswer();
      }
      if (url.pathname === "/v1/threads" && req.method === "POST") {
        const thread = { id: `th_${calls.length}`, title: "t", machineId: team ? "vm_scoped" : null, sessionId: "s_1", agent: "claude", model: "m1", createdAt: Date.now(), lastSeq: 0, status: "starting", marks: {} };
        if (team) scopedThreads.set(thread.id, thread);
        return Response.json({ thread });
      }
      const scopedRoute = /^\/v1\/threads\/([^/]+)(\/events)?$/.exec(url.pathname);
      const thread = scopedRoute && scopedThreads.get(scopedRoute[1]!);
      if (thread) return Response.json(scopedRoute[2] ? { events: [] } : { thread });
      return Response.json({});
    },
    websocket: {
      message(ws, raw) {
        // A subscribed thread is told what `liveEvents` holds, as the control plane sends a thread's log on.
        const m = JSON.parse(String(raw)) as { op?: string; type?: string; body?: { ids?: string[] }; threadId?: string };
        if (m.op === "ext" && m.type === "serve") {
          for (const id of m.body?.ids ?? []) projectionRegistrations.push({ ...ws.data, id });
        }
        if (m.op !== "sub" || !m.threadId) return;
        const thread = scopedThreads.get(m.threadId);
        if (thread) {
          const events = [{ seq: 1, at: Date.now(), ev: { t: "turn_end", stop: "end_turn" } }];
          ws.send(JSON.stringify({ op: "snapshot", threadId: m.threadId, thread, events }));
        }
        liveEvents.forEach((ev, i) => ws.send(JSON.stringify({ op: "event", threadId: m.threadId, e: { seq: i + 1, at: Date.now(), ev: typeof ev === "function" ? ev(m.threadId!) : ev } })));
      },
    },
  });
});
afterAll(() => {
  server.stop(true);
  removeDir(dir);
});

function bridge(name: string, o: { loginMs?: number; env?: Record<string, string>; tokenCommand?: string[] } = {}) {
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const updates: Json[] = [];
  cmux.onNotify = (_m, p) => void updates.push(p.update as Json);
  const statePath = join(dir, name, "sessions.json");
  const logins: number[] = [];
  const b = new Bridge(peer, {
    baseUrl: `http://127.0.0.1:${server.port}`,
    token: o.tokenCommand ? undefined : "tok",
    tokenCommand: o.tokenCommand,
    agent: "claude",
    size: "sm",
    statePath,
    modelLogin: async () => {
      logins.push(performance.now());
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
  const open = async (cloudTeam?: string) => (await cmux.request<{ sessionId: string }>("session/new", {
    cwd: undefined,
    mcpServers: [],
    ...(cloudTeam ? { _meta: { acpmux: { cloudTeam } } } : {}),
  })).sessionId;
  const prompt = (sessionId: string) => cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "hello" }] });
  return { b, cmux, open, prompt, updates, statePath, logins };
}

const created = () => calls.find((c) => c.path === "POST /v1/threads");
const until = async (what: () => unknown, ms = 5000) => {
  const end = Date.now() + ms;
  while (!what()) {
    if (Date.now() > end) throw new Error("did not happen in time");
    await sleep(10);
  }
};

test("the selected team signs the first requests and survives resume and fork", async () => {
  calls = [];
  const firstSocket = socketAuth.length;
  const team = "team_0123456789abcdef0123";
  const otherTeam = "team_123456789abcdef01234";
  const mint = join(dir, "mint-scoped");
  writeFileSync(mint, `test "$*" = "--team ${team}" || exit 1\nprintf '%s\\n' '${JSON.stringify({ access_token: "scoped-token", expires_in: 600, team })}'\n`);
  const tokenCommand = ["sh", mint];
  const x = bridge("scoped", { tokenCommand });
  const select = (cmux: RpcPeer, sessionId: string, value: string) => cmux.request<{ _meta: { "cmux.cloud": { team: string } } }>("session/set_config_option", { sessionId, configId: "cloud_team", value });
  let id: string;
  try {
    id = await x.open(team);
    await expect(select(x.cmux, id, otherTeam)).rejects.toThrow("Cloud did not start this chat in the selected team.");
    expect((await select(x.cmux, id, team))._meta["cmux.cloud"].team).toBe(team);
    expect((await x.prompt(id)).stopReason).toBe("end_turn");
    expect(calls.map((c) => c.path)).toEqual(expect.arrayContaining(["GET /v1/harnesses", "POST /v1/plan/admit", "POST /v1/threads"]));
    expect(socketAuth.slice(firstSocket)).toEqual([{ token: "scoped-token", team }]);
    expect(JSON.parse(readFileSync(x.statePath, "utf8"))[id]?.cloudTeam).toBe(team);
  } finally {
    x.b.close();
  }
  const y = bridge("scoped", { tokenCommand });
  try {
    await y.cmux.request("session/resume", { sessionId: id });
    const fork = await y.cmux.request<{ sessionId: string }>("session/fork", { sessionId: id });
    expect((await select(y.cmux, fork.sessionId, team))._meta["cmux.cloud"].team).toBe(team);
    expect(JSON.parse(readFileSync(y.statePath, "utf8"))[fork.sessionId]?.cloudTeam).toBe(team);
    expect(calls.every((c) => c.authorization === "Bearer scoped-token" && c.team === team)).toBe(true);
    expect(socketAuth.slice(firstSocket)).toEqual([{ token: "scoped-token", team }, { token: "scoped-token", team }]);
  } finally {
    y.b.close();
    scopedThreads.clear();
  }
});

test("the projection service restores a scoped folder after its bridge closes", async () => {
  const team = "team_0123456789abcdef0123";
  const other = "team_123456789abcdef01234";
  const baseUrl = `http://127.0.0.1:${server.port}`;
  const deployment = { baseUrl, space: "folder-serve-test" };
  const root = join(dir, "folder-serve");
  const statePath = join(root, "sessions.json");
  const registry = join(root, "cloud-v2-projections.json");
  mkdirSync(root);
  writeFileSync(join(root, "source.txt"), "linked folder\n");
  const command = join(root, "mint");
  const requests = join(root, "mint-requests");
  writeFileSync(command, `printf '%s\\n' "$*" >> "${requests}"\ntest "$*" = "--team ${team}" || exit 1\nprintf '%s\\n' '${JSON.stringify({ access_token: "projection-account", expires_in: 600, team })}'\n`);
  const original = new CloudClient({ ...deployment, team, token: "original-bridge" });
  const noLog = () => {};
  const service = serveRegisteredProjections(new CloudClient({ ...deployment, token: "legacy-account" }), statePath, deployment, ["sh", command], noLog);
  try {
    const projected = await folderStart(original, root, noLog, {
      statePath,
      env: { CMUX_CLOUD_V2_PROJECTION: "always" },
      scope: { ...deployment, team },
    });
    const id = projected.field.id;
    await until(() => projectionRegistrations.some((r) => r.id === id && r.token === "original-bridge"));
    stopProjections(original);
    const stored = JSON.parse(readFileSync(registry, "utf8"));
    expect(stored[id]).toMatchObject({ ...deployment, team });
    const first = projectionRegistrations.length;
    const legacy = { cwd: root, at: Date.now() };
    writeFileSync(registry, JSON.stringify({
      ...stored,
      fd_legacy_restore: legacy,
      fd_other_backend: { ...legacy, ...deployment, baseUrl: "https://another.example", team: other },
      fd_other_space: { ...legacy, ...deployment, space: "another-space", team: other },
    }));
    await service.refresh();
    await until(() => projectionRegistrations.slice(first).some((r) => r.id === id)
      && projectionRegistrations.slice(first).some((r) => r.id === "fd_legacy_restore"));
    expect(projectionRegistrations.slice(first)).toEqual(expect.arrayContaining([
      { id, token: "projection-account", team },
      { id: "fd_legacy_restore", token: "legacy-account", team: null },
    ]));
    expect(projectionRegistrations.slice(first).every((r) => r.id === id || r.id === "fd_legacy_restore")).toBe(true);
    expect(readFileSync(requests, "utf8").trim()).toBe(`--team ${team}`);
  } finally {
    stopProjections(original);
    service.close();
  }
});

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

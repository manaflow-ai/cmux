import { afterAll, beforeAll, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { MCP_TOOLS } from "../packages/client/src/mcp.ts";
import { FEATURES } from "../server/control/src/features/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The CLI as a subprocess, and the MCP server over stdio and HTTP, against a real control
// plane with the local driver and the echo agent.

const MAIN = resolve(import.meta.dir, "../apps/cli/src/main.ts");
const LONG = Array.from({ length: 400 }, (_, i) => `w${i}`).join(" ");

let app: Awaited<ReturnType<typeof start>>;
let locked: Awaited<ReturnType<typeof start>>; // a second control plane that wants a token
const cfg = tempDir("cli-cfg");
const data = join(tempDir("cli-data"), "d");
const slow = process.env.ECHO_TOKEN_MS;

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "10"; // machines inherit it: a long prompt is a turn long enough to interrupt
  app = await start({ port: 0, dataDir: `${data}-a`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
  locked = await start({ port: 0, dataDir: `${data}-b`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "sekret" });
});
afterAll(() => {
  app.stop();
  locked.stop();
  if (slow === undefined) delete process.env.ECHO_TOKEN_MS;
  else process.env.ECHO_TOKEN_MS = slow;
  removeDir(cfg, dirname(data));
});

type Ran = { code: number; stdout: string; stderr: string; json: <T = Record<string, unknown>>() => T };

async function cli(args: string[], o: { stdin?: string; url?: string; cmd?: string[] } = {}): Promise<Ran> {
  const p = Bun.spawn([...(o.cmd ?? ["bun", MAIN]), ...args], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: o.url ?? app.url, CLOUD_TS_CONFIG_DIR: cfg, CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "" },
    stdin: o.stdin === undefined ? "ignore" : new Response(o.stdin).body!,
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { code, stdout, stderr, json: () => JSON.parse(stdout) };
}

test("a local chat that cannot move is refused before registration", async () => {
  const chats = async () => {
    const list = await cli(["move", "ls", "--json"]);
    expect(list.code).toBe(0);
    return list.json<{ chats: unknown[] }>().chats;
  };
  const before = await chats();
  expect(before).toBeArray();
  for (const agent of ["gemini", "codex"]) {
    const result = await cli(["move", "to-cloud", "--agent", agent, "--session", "local-personal", "--cwd", cfg, "--home", cfg, "--json"]);
    expect(result.code).not.toBe(0);
    const code = agent === "codex" ? "move.no_transcript" : expect.stringMatching(/^move\.(no_transcript|unsupported_harness)$/);
    expect(result.json()).toMatchObject({ ok: false, error: { code } });
    expect(await chats()).toEqual(before);
  }
});

test("start-chat --wait --timings answers the reply and where the start's time went", async () => {
  const r = await cli(["start-chat", "--agent", "echo", "--prompt", "Reply with exactly: ok", "--wait", "--timings", "--json"]);
  expect(r.code).toBe(0);
  const j = r.json<{ thread_id: string; machine_id: string; state: string; reply: string; path: string; stages: Record<string, number> }>();
  expect(j.reply).toBe("ok");
  expect(j.state).toBe("ended");
  expect(j.machine_id).toStartWith("m_");
  for (const k of ["request", "machine_ready", "session_ready", "prompt_sent", "first_text", "turn_end", "total"]) expect(j.stages[k]).toBeNumber();
  expect(["pool", "cold"]).toContain(j.path);
  expect(r.stderr).toContain("session_ready");
  expect(r.stderr).toContain("path: ");
});

test("chat send, state, read, last and ls go on with the last chat", async () => {
  const started = await cli(["chat", "--agent", "echo", "-w", "Reply with exactly: first"]);
  expect(started.code).toBe(0);
  expect(started.stdout).toBe("first\n");

  const sent = await cli(["chat", "send", "-w", "hello there"]);
  expect(sent.code).toBe(0);
  expect(sent.stdout).toBe("echo: hello there\n");

  const state = (await cli(["chat", "state", "--json"])).json<{ thread_id: string; state: string; reply: string; machine_id: string }>();
  expect(state).toMatchObject({ state: "ended", reply: "echo: hello there" });

  const read = await cli(["chat", "read", state.thread_id]);
  expect(read.stdout).toContain("> Reply with exactly: first\nfirst\n");
  expect(read.stdout).toContain("> hello there\necho: hello there\n");
  const tail = (await cli(["chat", "read", "--limit", "1", "--json"])).json<{ events: { t: string }[]; truncated: boolean }>();
  expect(tail.events).toHaveLength(1);
  expect(tail.truncated).toBe(true);

  expect((await cli(["chat", "last"])).stdout).toBe("echo: hello there\n");
  const ls = (await cli(["chat", "ls", "--json"])).json<{ chats: { thread_id: string }[] }>();
  expect(ls.chats.map((c) => c.thread_id)).toContain(state.thread_id);

  // Without --wait, send answers at once; wait then prints the reply.
  const plain = (await cli(["chat", "send", state.thread_id, "again", "--json"])).json<{ sent: boolean; state?: string }>();
  expect(plain.sent).toBe(true);
  expect(plain.state).toBeUndefined();
  expect((await cli(["chat", "wait", state.thread_id])).stdout).toBe("echo: again\n");
});

test("a turn that outlasts --timeout exits 3, and interrupt ends it", async () => {
  const started = (await cli(["start-chat", "--agent", "echo", "--json"])).json<{ thread_id: string; sent: boolean }>();
  expect(started.sent).toBe(false);
  const slowTurn = await cli(["chat", "send", started.thread_id, LONG, "--wait", "--timeout", "300ms", "--json"]);
  expect(slowTurn.code).toBe(3);
  expect(slowTurn.json()).toMatchObject({ timed_out: true, state: "running" });
  expect((await cli(["chat", "interrupt", started.thread_id, "--json"])).json()).toMatchObject({ interrupted: true });
  const ended = await cli(["chat", "state", started.thread_id, "--wait", "10", "--json"]);
  expect(ended.code).toBe(0);
  expect(ended.json()).toMatchObject({ state: "ended", stop: "cancelled" });
});

test("a prompt sent during a turn is queued: state lists it, unqueue drops it, --wait answers the queued turn's reply; harness ls", async () => {
  const short = Array.from({ length: 60 }, (_, i) => `w${i}`).join(" "); // about 1.2 s at 10 ms a token
  const started = (await cli(["start-chat", "--agent", "echo", "-p", short, "--json"])).json<{ thread_id: string }>();
  const id = started.thread_id;
  const dropped = (await cli(["chat", "send", id, "never runs", "--json"])).json<{ prompt_id: string }>();
  expect(dropped.prompt_id).toMatch(/^p_/);
  const second = cli(["chat", "send", id, "Reply with exactly: second", "--wait", "--json"]);
  let state: { state: string; queued?: { prompt_id: string; text: string }[] } = { state: "" };
  for (const end = Date.now() + 5000; Date.now() < end && (state.queued?.length ?? 0) < 2; await Bun.sleep(30)) state = (await cli(["chat", "state", id, "--json"])).json();
  expect(state.state).toBe("running");
  expect(state.queued?.map((q) => q.text)).toEqual(["never runs", "Reply with exactly: second"]);
  expect((await cli(["chat", "unqueue", id, dropped.prompt_id, "--json"])).json()).toMatchObject({ unqueued: true });
  // The wait does not end with the first turn: it answers the queued prompt's own turn.
  const r = await second;
  expect(r.code).toBe(0);
  expect(r.json()).toMatchObject({ state: "ended", reply: "second" });
  const after = (await cli(["chat", "state", id, "--json"])).json<{ state: string; reply: string; queued?: unknown }>();
  expect([after.state, after.reply, after.queued]).toEqual(["ended", "second", undefined]);
  expect((await cli(["chat", "read", id])).stdout).not.toContain("echo: never runs");

  const hs = (await cli(["harness", "ls", "--json"])).json<{ harnesses: { id: string; available: boolean }[] }>().harnesses;
  expect(hs.map((h) => h.id)).toEqual(expect.arrayContaining(["claude", "codex"]));
  expect((await cli(["chat", "config", id, "--json"])).code).toBe(2);
});

test("machine verbs: new, ls, exec, pause, resume, snapshot, rm, and exit codes", async () => {
  const made = (await cli(["machine", "new", "--name", "dev", "--size", "small", "--json"])).json<{ machine_id: string; name: string; size: string }>();
  expect(made).toMatchObject({ name: "dev", size: "sm" });
  const ls = await cli(["machine", "ls"]);
  expect(ls.stdout).toContain("dev");
  expect(ls.stdout).not.toContain("pool-sm");
  expect((await cli(["vm", "ls", "--all", "--json"])).json<{ machines: unknown[] }>().machines.length).toBeGreaterThan(1);

  const out = await cli(["machine", "exec", "dev", "--", "echo one; echo two >&2; exit 3"]);
  expect(out).toMatchObject({ code: 3, stdout: "one\n", stderr: "two\n" });
  const argv = (await cli(["exec", "dev", "--json", "--", "/bin/echo", "a b", "c"])).json();
  expect(argv).toMatchObject({ exit_code: 0, stdout: "a b c\n" });

  expect((await cli(["machine", "stop", "dev", "--json"])).json()).toMatchObject({ state: "paused" });
  expect((await cli(["machine", "status", made.machine_id, "--json"])).json()).toMatchObject({ state: "paused" });
  // exec resumes a paused machine first.
  expect((await cli(["machine", "exec", "dev", "--", "/bin/echo", "back"])).stdout).toBe("back\n");
  expect((await cli(["machine", "pause", "dev", "--json"])).json()).toMatchObject({ state: "paused" });
  expect((await cli(["machine", "start", "dev", "--json"])).json()).toMatchObject({ state: "ready" });

  expect((await cli(["machine", "snapshot", "dev", "--json"])).json<{ snapshot_id: string }>().snapshot_id).toStartWith("snap_");

  const noYes = await cli(["machine", "rm", "dev"]);
  expect(noYes.code).toBe(2);
  expect((await cli(["machine", "rm", "dev", "--yes", "--json"])).json()).toMatchObject({ deleted: true, machine_id: made.machine_id });
  const gone = await cli(["machine", "status", "dev", "--json"]);
  expect(gone.code).toBe(5);
  expect(gone.json()).toMatchObject({ ok: false, error: { code: "machine.not_found" } });
});

test("a verb whose feature the server lacks says so and exits 6", async () => {
  // A control plane built without the SSH feature: the route does not exist there at all.
  const bare = await start({ port: 0, dataDir: `${data}-c`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: FEATURES.filter((f) => f.name !== "net") });
  try {
    const m = (await cli(["machine", "new", "--name", "later", "--json"], { url: bare.url })).json<{ machine_id: string }>();
    const r = await cli(["machine", "ssh", "later", "--json"], { url: bare.url });
    expect(r.code).toBe(6);
    expect(r.json<{ error: { code: string } }>().error.code).toBe("server.unavailable");
    expect(r.stderr).toContain("not available on this server");
    await cli(["machine", "rm", m.machine_id, "--yes"], { url: bare.url });
  } finally {
    bare.stop();
    removeDir(`${data}-c`);
  }
});

test("files, terminals and ssh reach the machine through the stream features", async () => {
  const m = (await cli(["machine", "new", "--name", "box", "--json"])).json<{ machine_id: string }>();
  const ok = async (args: string[], stdin?: string) => {
    const r = await cli([...args, "--json"], { stdin });
    expect([args.join(" "), r.code, r.stderr]).toEqual([args.join(" "), 0, ""]);
    return r.json<Record<string, any>>();
  };
  expect(await ok(["machine", "files", "put", "notes/a.txt", "--machine", "box"], "hello file\n")).toMatchObject({ size: 11 });
  expect((await ok(["machine", "files", "ls", "notes", "--machine", "box"])).entries).toMatchObject([{ name: "a.txt", type: "file", size: 11 }]);
  expect(await ok(["machine", "files", "cat", "notes/a.txt", "--machine", "box"])).toMatchObject({ content: "hello file\n", truncated: false });
  expect((await cli(["machine", "files", "cat", "notes/a.txt", "--machine", "box"])).stdout).toBe("hello file\n");
  await ok(["machine", "files", "mv", "notes/a.txt", "notes/b.txt", "--machine", "box"]);
  expect(await ok(["machine", "files", "stat", "notes/b.txt", "--machine", "box"])).toMatchObject({ name: "b.txt", size: 11 });
  await ok(["machine", "files", "rm", "notes", "--recursive", "--machine", "box"]);
  expect((await cli(["machine", "files", "stat", "notes/b.txt", "--machine", "box", "--json"])).code).toBe(5);

  expect((await ok(["machine", "term", "ls", "--machine", "box"])).terminals).toEqual([]);

  const ssh = await ok(["machine", "ssh", "box", "--print"]);
  expect(ssh.command).toBe(`ssh -F ${ssh.config} ${ssh.host}`);
  const conf = readFileSync(ssh.config, "utf8");
  expect(conf).toContain(`machine ssh-proxy ${m.machine_id}`);
  expect(conf).not.toContain("sekret");
  expect(ssh.private_key).toBeUndefined();
  await cli(["machine", "rm", m.machine_id, "--yes"]);
});

test("lifecycle verbs reach the machine lifecycle routes: resize, rename, keep, keep-warm, ttl, snapshots, fork, restore, limits, spares", async () => {
  const m = (await cli(["machine", "new", "--name", "life", "--json"])).json<{ machine_id: string }>();
  const ok = async (args: string[]) => {
    const r = await cli([...args, "--json"]);
    expect([args.join(" "), r.code, r.stderr]).toEqual([args.join(" "), 0, ""]);
    return r.json<Record<string, any>>();
  };
  await cli(["machine", "exec", "life", "--", "echo v1 > note.txt"]);
  expect(await ok(["machine", "resize", "life", "--size", "lg"])).toMatchObject({ size: "lg", resized_from: "sm" });
  expect(await ok(["machine", "rename", "life", "life2"])).toMatchObject({ name: "life2", machine_id: m.machine_id });
  expect(await ok(["machine", "keep-warm", "life2", "--for", "4h"])).toMatchObject({ idle_pause_ms: 4 * 3600_000 });
  const kept = await ok(["machine", "keep", "life2", "--for", "1h"]);
  expect(kept.keep).toBe(true);
  expect(kept.keep_until).toBeGreaterThan(Date.now() + 3500_000);
  expect(await ok(["machine", "keep", "life2", "--off"])).toMatchObject({ keep: false, keep_until: null });
  expect((await ok(["machine", "ttl", "life2", "2h"])).ttl_at).toBeGreaterThan(Date.now() + 7000_000);
  expect(await ok(["machine", "ttl", "life2", "off"])).toMatchObject({ ttl_at: null });
  expect(await ok(["machine", "status", "life2"])).toMatchObject({ size: "lg", keep_until: null });

  const snap = await ok(["machine", "snapshot", "life2", "--name", "before"]);
  expect(snap).toMatchObject({ machine_id: m.machine_id, name: "before" });
  const mine = async () => ((await ok(["machine", "snapshot", "ls"])).snapshots as { machine_id: string }[]).filter((x) => x.machine_id === m.machine_id);
  expect(await mine()).toMatchObject([{ snapshot_id: snap.snapshot_id, name: "before", machine_id: m.machine_id }]);
  expect((await ok(["machine", "snapshot", "ls", "life2"])).snapshots).toHaveLength(1);

  // A fork has the disk as it is now; a restore puts the snapshot's disk back under the same name.
  await cli(["machine", "exec", "life2", "--", "echo v2 > note.txt"]);
  const fork = await ok(["machine", "fork", "life2", "--name", "life-fork"]);
  expect(fork).toMatchObject({ name: "life-fork", forked_from: m.machine_id });
  expect((await cli(["machine", "exec", "life-fork", "--", "cat note.txt"])).stdout).toBe("v2\n");
  const restored = await ok(["machine", "restore", "life2", "before"]);
  expect(restored).toMatchObject({ name: "life2", size: "lg", replaced: m.machine_id, restored_from: snap.snapshot_id });
  expect(restored.machine_id).not.toBe(m.machine_id);
  expect((await cli(["machine", "exec", "life2", "--", "cat note.txt"])).stdout).toBe("v1\n");
  const fromSnap = await ok(["machine", "new", "from-snap", "--snapshot", "before"]);
  expect(fromSnap).toMatchObject({ name: "from-snap", new_machine: true });
  expect((await cli(["machine", "exec", "from-snap", "--", "cat note.txt"])).stdout).toBe("v1\n");
  expect(await ok(["machine", "snapshot", "rm", "before", "--yes"])).toMatchObject({ deleted: true });
  expect(await mine()).toEqual([]);

  // Caps: the operator (the local admin here) sets them; a create over the cap is refused, exit 1.
  const usage = await ok(["limits"]);
  expect(usage).toMatchObject({ team_id: "local", max_machines: null });
  expect(await ok(["limits", "set", "--team", "local", "--max-machines", String(usage.machines)])).toMatchObject({ max_machines: usage.machines });
  const refused = await cli(["machine", "new", "--name", "over", "--json"]);
  expect(refused.code).toBe(1);
  expect(refused.json<{ error: { message: string } }>().error.message).toContain("machine limit reached");
  expect(await ok(["limits", "set", "--team", "local", "--max-machines", "none"])).toMatchObject({ max_machines: null });
  expect((await ok(["machine", "spares"])).spares).toMatchObject([{ size: "sm", want_paused: 0 }]);
  expect((await ok(["env", "ls"])).environments).toEqual([]);
  for (const name of ["life2", "life-fork", "from-snap"]) await cli(["machine", "rm", name, "--yes"]);
});

test("machine shell passes piped input to a terminal on the machine and exits with its code", async () => {
  const m = (await cli(["machine", "new", "--name", "term", "--json"])).json<{ machine_id: string }>();
  const r = await cli(["machine", "shell", "term"], { stdin: "echo marker-$((40+2))\nexit 7\n" });
  expect(r.stdout).toContain("marker-42");
  expect(r.code).toBe(7);

  // At a terminal: raw mode, the window's size and its changes reach the machine, Enter ~ . detaches.
  let out = "";
  const p = Bun.spawn(["bun", MAIN, "machine", "shell", "term"], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: app.url, CLOUD_TS_CONFIG_DIR: cfg },
    terminal: { cols: 91, rows: 27, data: (_t, d) => void (out += Buffer.from(d).toString()) },
  });
  const seen = async (s: string) => {
    for (const end = Date.now() + 10_000; !out.includes(s); await Bun.sleep(10)) if (Date.now() > end) throw new Error(`no ${s} in ${JSON.stringify(out)}`);
  };
  await seen("connected");
  p.terminal!.write("echo size-$(stty size | tr ' ' x)\r");
  await seen("size-27x91");
  p.terminal!.resize(100, 30);
  p.terminal!.write("echo size-$(stty size | tr ' ' x)\r");
  await seen("size-30x100");
  p.terminal!.write("\r~.");
  expect(await p.exited).toBe(0);
  expect(out).toContain("detached");
  p.terminal!.close();
  await cli(["machine", "rm", m.machine_id, "--yes"]);
});

test("usage, missing server and unknown records have their own exit codes", async () => {
  expect((await cli(["machine", "ls", "--nope"])).code).toBe(2);
  expect((await cli(["frobnicate"])).code).toBe(2);
  expect((await cli(["start-chat", "--size", "huge", "--prompt", "x"])).code).toBe(2);
  expect((await cli(["chat", "state", "th_missing", "--json"])).code).toBe(5);
  const down = await cli(["machine", "ls", "--json"], { url: "http://127.0.0.1:9" });
  expect(down.code).toBe(7);
  expect(down.json()).toMatchObject({ ok: false, error: { code: "server.unreachable" } });
  const help = await cli(["--help"]);
  expect(help.code).toBe(0);
  expect(help.stdout).toContain("EXIT CODES");
  expect((await cli(["machine", "exec", "--help"])).stdout).toContain("cloud-ts machine exec");
});

test("whoami, login with a token, logout", async () => {
  expect((await cli(["whoami", "--json"])).json()).toMatchObject({ signed_in: true, user_id: "local", token: "none" });
  // A server without accounts or a token: login records it and says no sign-in is needed.
  expect((await cli(["login", "--json"])).json()).toMatchObject({ method: "none" });

  const anon = await cli(["whoami", "--json"], { url: locked.url });
  expect(anon.code).toBe(4);
  expect(anon.json()).toMatchObject({ ok: false, error: { code: "auth.required" } });
  expect((await cli(["login", "--token-stdin"], { url: locked.url, stdin: "wrong\n" })).code).toBe(4);
  const login = await cli(["login", "--token-stdin", "--json"], { url: locked.url, stdin: "sekret\n" });
  expect(login.json()).toMatchObject({ signed_in: true, method: "token" });
  expect(login.stdout).not.toContain("sekret");
  expect((await cli(["whoami", "--json"], { url: locked.url })).json()).toMatchObject({ signed_in: true, token: "saved" });
  // The saved token belongs to that server only.
  expect((await cli(["whoami", "--json"])).json()).toMatchObject({ token: "none" });
  expect((await cli(["logout", "--json"], { url: locked.url })).json()).toMatchObject({ signed_out: true, had_token: true });
  expect((await cli(["whoami"], { url: locked.url })).code).toBe(4);
});

test("accounts: signup, password and device-code login, tokens, teams and team scope", async () => {
  // Each person has their own config folder, as on their own computer.
  const home = (n: string) => join(cfg, n);
  const as = async (who: string, args: string[], stdin?: string) => {
    const p = Bun.spawn(["bun", MAIN, ...args], {
      env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: locked.url, CLOUD_TS_CONFIG_DIR: home(who), CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "", CLOUD_TS_LOGIN_POLL_MS: "100" },
      stdin: stdin === undefined ? "ignore" : new Response(stdin).body!,
      stdout: "pipe",
      stderr: "pipe",
    });
    const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
    return { code, stdout, stderr, json: <T = Record<string, any>>() => JSON.parse(stdout) as T };
  };
  const ann = (await as("ann", ["signup", "--email", "ann@example.com", "--name", "Ann", "--password-stdin", "--json"], "correct horse\n")).json();
  expect(ann).toMatchObject({ signed_in: true, email: "ann@example.com", method: "signup", team_name: "Personal", role: "admin" });
  expect((await as("ann", ["whoami", "--json"])).json()).toMatchObject({ user_id: ann.user_id, token: "saved", via: "token" });
  expect((await as("ann", ["login", "--email", "ann@example.com", "--password-stdin"], "wrong password\n")).code).toBe(4);

  // Device code: one terminal shows a code, the person approves it elsewhere, the first terminal gets a token.
  const waiting = Bun.spawn(["bun", MAIN, "login", "--device", "--no-browser", "--json"], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: locked.url, CLOUD_TS_CONFIG_DIR: home("ann-laptop"), CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "", CLOUD_TS_LOGIN_POLL_MS: "100" },
    stdout: "pipe",
    stderr: "pipe",
  });
  let shown = "";
  const dec = new TextDecoder();
  const errs = waiting.stderr.getReader();
  while (!/the code [A-Z]{4}-[A-Z]{4}/.test(shown)) {
    const { value, done } = await errs.read();
    if (done) break;
    shown += dec.decode(value);
  }
  errs.releaseLock();
  const code = /the code ([A-Z]{4}-[A-Z]{4})/.exec(shown)![1]!;
  expect((await as("ann", ["login", "--approve", code, "--email", "ann@example.com", "--password-stdin", "--json"], "correct horse\n")).json()).toMatchObject({ approved: true });
  expect(await waiting.exited).toBe(0);
  expect(JSON.parse(await new Response(waiting.stdout).text())).toMatchObject({ method: "device", user_id: ann.user_id });

  // Tokens: only the person mints one; it works until revoked.
  expect((await as("ann", ["token", "create", "ci", "--json"])).code).toBe(4); // a token cannot mint a token
  const tok = (await as("ann", ["token", "create", "ci", "--email", "ann@example.com", "--password-stdin", "--json"], "correct horse\n")).json();
  expect(tok.token).toStartWith("cmux_pat_");
  writeFileSync(join(cfg, "ci.token"), `${tok.token}\n`, { mode: 0o600 });
  expect((await as("nobody", ["whoami", "--token-file", join(cfg, "ci.token"), "--json"])).json()).toMatchObject({ user_id: ann.user_id, token: "flag" });
  expect((await as("ann", ["token", "ls", "--json"])).json().tokens.map((t: { name: string }) => t.name)).toContain("ci");
  expect((await as("ann", ["token", "revoke", "ci", "--json"])).json()).toMatchObject({ revoked: true, token_id: tok.token_id });
  expect((await as("nobody", ["whoami", "--token-file", join(cfg, "ci.token"), "--json"])).code).toBe(4);

  // Teams: a machine belongs to the team it was made in; another account sees it only once added to that team.
  const team = (await as("ann", ["team", "create", "Crew", "--email", "ann@example.com", "--password-stdin", "--json"], "correct horse\n")).json();
  expect(team).toMatchObject({ name: "Crew", role: "admin" });
  expect((await as("ann", ["login", "--email", "ann@example.com", "--password-stdin", "--team", "Crew", "--json"], "correct horse\n")).json()).toMatchObject({ team_id: team.team_id, team_name: "Crew" });
  const m = (await as("ann", ["machine", "new", "--name", "shared", "--json"])).json();
  const bob = (await as("bob", ["signup", "--email", "bob@example.com", "--password-stdin", "--json"], "battery staple\n")).json();
  expect((await as("bob", ["machine", "status", m.machine_id, "--json"])).code).toBe(5);
  expect((await as("bob", ["team", "members", team.team_id, "--json"])).code).toBe(5); // not a member: to him there is no such team
  expect((await as("bob", ["login", "--email", "bob@example.com", "--password-stdin", "--team", team.team_id], "battery staple\n")).code).toBe(5);
  expect((await as("ann", ["team", "add", "--user", bob.user_id, "--json"])).json()).toMatchObject({ added: true, role: "member" });
  expect((await as("ann", ["team", "members", "--json"])).json().members.map((x: { email: string }) => x.email)).toEqual(["ann@example.com", "bob@example.com"]);
  expect((await as("bob", ["login", "--email", "bob@example.com", "--password-stdin", "--team", "Crew", "--json"], "battery staple\n")).json()).toMatchObject({ team_id: team.team_id, role: "member" });
  expect((await as("bob", ["machine", "status", "shared", "--json"])).json()).toMatchObject({ machine_id: m.machine_id });
  expect((await as("bob", ["team", "add", "--invite", "eve@example.com"])).code).toBe(4); // admins only
  expect((await as("ann", ["team", "remove", bob.user_id, "--json"])).json()).toMatchObject({ removed: true });
  expect((await as("bob", ["machine", "status", "shared", "--json"])).code).toBe(4); // his token for that team died with the membership

  // logout revokes the saved token on the server, not only on this computer.
  const saved = JSON.parse(readFileSync(join(home("ann"), "config.json"), "utf8")).servers[locked.url].token as string;
  await as("ann", ["machine", "rm", "shared", "--yes"]);
  expect((await as("ann", ["logout", "--json"])).json()).toMatchObject({ signed_out: true, had_token: true, revoked: true });
  writeFileSync(join(cfg, "old.token"), saved, { mode: 0o600 });
  expect((await as("nobody", ["whoami", "--token-file", join(cfg, "old.token")])).code).toBe(4);
}, 60_000);

// ---------- MCP ----------

type Rpc = { id?: number; result?: Record<string, unknown>; error?: { code: number; message: string } };
type ToolAnswer = { structuredContent: Record<string, unknown>; isError?: boolean; content: { type: string; text: string }[] };
const call = (id: number, name: string, args: object = {}) => ({ jsonrpc: "2.0", id, method: "tools/call", params: { name, arguments: args } });
const INIT = { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "0" } } };

test("MCP over stdio: initialize, list tools, call them", async () => {
  const messages = [
    INIT,
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 2, method: "tools/list" },
    call(3, "chat_start", { agent: "echo", prompt: "Reply with exactly: from mcp", wait: true }),
    call(4, "machine_list"),
    call(5, "machine_exec", { command: [] }),
    call(6, "chat_send", { thread: "th_x", text: "x", extra: 1 }),
    call(7, "machine_status", { machine: "nope" }),
    call(8, "cloud_machines"),
    { jsonrpc: "2.0", id: 9, method: "nope/nope" },
  ];
  const r = await cli(["mcp"], { stdin: `${messages.map((m) => JSON.stringify(m)).join("\n")}\n` });
  expect(r.code).toBe(0);
  const by = new Map(r.stdout.trim().split("\n").map((l) => JSON.parse(l) as Rpc).map((m) => [m.id, m]));
  expect(by.size).toBe(9); // the notification gets no answer
  expect(by.get(1)!.result).toMatchObject({ protocolVersion: "2025-06-18", serverInfo: { name: "cloud-ts" }, capabilities: { tools: {} } });

  const tools = by.get(2)!.result!.tools as { name: string; description: string; inputSchema: { type: string; additionalProperties: boolean } }[];
  expect(tools.map((t) => t.name)).toEqual(MCP_TOOLS.map((t) => t.name));
  for (const want of ["machine_list", "machine_create", "machine_exec", "machine_pause", "machine_resume", "machine_delete", "chat_start", "chat_send", "chat_state", "chat_read", "chat_interrupt"])
    expect(tools.map((t) => t.name)).toContain(want);
  for (const t of tools) {
    expect(t.description.length).toBeGreaterThan(10);
    expect(t.inputSchema).toMatchObject({ type: "object", additionalProperties: false });
  }

  const started = by.get(3)!.result as ToolAnswer;
  expect(started.isError).toBeUndefined();
  expect(started.structuredContent).toMatchObject({ state: "ended", reply: "from mcp", sent: true });
  expect(JSON.parse(started.content[0]!.text)).toEqual(started.structuredContent);
  expect(((by.get(4)!.result as ToolAnswer).structuredContent.machines as unknown[]).length).toBeGreaterThan(0);
  expect(by.get(5)!.result).toMatchObject({ isError: true, structuredContent: { error: { code: "tool.bad_arguments" } } });
  expect(by.get(6)!.result).toMatchObject({ isError: true, structuredContent: { error: { code: "tool.bad_arguments" } } });
  expect(by.get(7)!.result).toMatchObject({ isError: true, structuredContent: { error: { code: "machine.not_found" } } });
  expect((by.get(8)!.result as ToolAnswer).structuredContent.machines).toBeArray(); // the current Cloud's name still calls
  expect(by.get(9)!.error!.code).toBe(-32601);
});

test("MCP over HTTP at /mcp: the same tools drive a chat end to end", async () => {
  const rpc = async (body: unknown, url = app.url, headers: Record<string, string> = {}) =>
    fetch(`${url}/mcp`, { method: "POST", headers: { "content-type": "application/json", accept: "application/json, text/event-stream", ...headers }, body: JSON.stringify(body) });
  const tool = async (name: string, args: object = {}) => ((await (await rpc(call(1, name, args))).json()) as Rpc).result as ToolAnswer;

  expect(((await (await rpc(INIT)).json()) as Rpc).result).toMatchObject({ serverInfo: { name: "cloud-ts" } });
  expect((await rpc({ jsonrpc: "2.0", method: "notifications/initialized" })).status).toBe(202);
  const batch = (await (await rpc([{ jsonrpc: "2.0", id: 1, method: "ping" }, { jsonrpc: "2.0", id: 2, method: "tools/list" }])).json()) as Rpc[];
  expect((batch[1]!.result!.tools as { name: string }[]).map((t) => t.name)).toEqual(MCP_TOOLS.map((t) => t.name));
  expect((await fetch(`${app.url}/mcp`)).status).toBe(405);

  const started = (await tool("chat_start", { agent: "echo", prompt: "Reply with exactly: over http", wait: true })).structuredContent as {
    thread_id: string;
    machine_id: string;
    reply: string;
  };
  expect(started.reply).toBe("over http");
  const sent = (await tool("chat_send", { thread: started.thread_id, text: "next", wait: true })).structuredContent;
  expect(sent).toMatchObject({ state: "ended", reply: "echo: next" });
  const read = (await tool("chat_read", { thread: started.thread_id })).structuredContent.events as { t: string; text?: string }[];
  expect(read.filter((e) => e.t === "user").map((e) => e.text)).toEqual(["Reply with exactly: over http", "next"]);
  const exec = (await tool("machine_exec", { machine: started.machine_id, command: ["echo $((6*7))"] })).structuredContent;
  expect(exec).toMatchObject({ exit_code: 0, stdout: "42\n" });

  // A long turn: the HTTP server caps the wait, answers the state so far, and interrupt ends it.
  await tool("chat_send", { thread: started.thread_id, text: LONG });
  expect((await tool("chat_state", { thread: started.thread_id })).structuredContent.state).toBe("running");
  expect((await tool("chat_interrupt", { thread: started.thread_id })).structuredContent).toMatchObject({ interrupted: true });
  expect((await tool("chat_state", { thread: started.thread_id, wait_s: 8 })).structuredContent).toMatchObject({ state: "ended", stop: "cancelled" });
  expect(await tool("machine_delete", { machine: started.machine_id })).toMatchObject({ structuredContent: { deleted: true } });

  // The caller's credentials decide: no token is refused, the token passes through to the API.
  expect((await rpc(call(1, "machine_list"), locked.url)).status).toBe(401);
  const ok = ((await (await rpc(call(1, "account_get"), locked.url, { authorization: "Bearer sekret" })).json()) as Rpc).result as ToolAnswer;
  expect(ok.structuredContent).toMatchObject({ signed_in: true });
});

test("the CLI compiles to one binary that runs", async () => {
  const bin = join(cfg, "cloud-ts");
  const b = Bun.spawnSync(["bun", "build", "--compile", MAIN, "--outfile", bin], { env: { ...process.env, BUN_OPTIONS: "" }, stderr: "pipe", stdout: "pipe" });
  expect(b.exitCode).toBe(0);
  const r = await cli(["machine", "ls", "--all", "--json"], { cmd: [bin] });
  expect(r.code).toBe(0);
  expect(r.json<{ machines: unknown[] }>().machines).toBeArray();
  expect((await cli(["--version"], { cmd: [bin] })).stdout).toStartWith("cloud-ts ");
}, 60_000);

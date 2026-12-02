import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { MCP_TOOLS } from "../packages/client/src/mcp.ts";
import { start } from "../server/control/src/main.ts";

// The CLI as a subprocess, and the MCP server over stdio and HTTP, against a real control
// plane with the local driver and the echo agent.

const MAIN = resolve(import.meta.dir, "../apps/cli/src/main.ts");
const LONG = Array.from({ length: 400 }, (_, i) => `w${i}`).join(" ");

let app: Awaited<ReturnType<typeof start>>;
let locked: Awaited<ReturnType<typeof start>>; // a second control plane that wants a token
const cfg = mkdtempSync(join(tmpdir(), "cloud-ts-cli-test-"));
const data = `/tmp/cloud-ts-cli-test-${process.pid}`;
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
  for (const d of [cfg, `${data}-a`, `${data}-b`]) rmSync(d, { recursive: true, force: true });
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

test("a verb whose route another area adds says so and exits 6", async () => {
  const m = (await cli(["machine", "new", "--name", "later", "--json"])).json<{ machine_id: string }>();
  for (const args of [
    ["machine", "resize", "later", "--size", "lg"],
    ["machine", "rename", "later", "newer"],
    ["machine", "keep-warm", "later", "--for", "4h"],
    ["machine", "keep", "later"],
    ["machine", "fork", "later"],
    ["machine", "ssh", "later"],
    ["machine", "snapshot", "ls"],
    ["env", "ls"],
  ]) {
    const r = await cli([...args, "--json"]);
    expect([args.join(" "), r.code]).toEqual([args.join(" "), 6]);
    expect(r.json<{ error: { code: string; message: string } }>().error.code).toBe("server.unavailable");
    expect(r.stderr).toContain("not available on this server");
  }
  await cli(["machine", "rm", m.machine_id, "--yes"]);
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

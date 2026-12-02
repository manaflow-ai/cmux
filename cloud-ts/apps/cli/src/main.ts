#!/usr/bin/env bun
import { CloudClient } from "../../../packages/client/src/index.ts";
import { EXIT, OpError, Ops, toOpError } from "../../../packages/client/src/ops.ts";
import { type FlagSpec, integer, type Parsed, parseArgs, seconds, usage } from "./args.ts";
import { clearLogin, lastChat, type Resolved, resolve, saveLogin, setLastChat } from "./config.ts";

// The cloud-ts CLI: every verb is one Ops function (packages/client/src/ops.ts), the same one
// its MCP tool runs. Startup is kept short: nothing is loaded here that the first request does
// not need; help, the shell and the MCP server are imported when their command runs.

export const VERSION = "0.1.0";

type Result = Record<string, unknown>;
type Ctx = Parsed & { ops: Ops; cfg: Resolved; json: boolean; quiet: boolean };
type Cmd = {
  spec?: FlagSpec;
  /** A result object (its `exit` becomes the exit code), or an exit code when the command printed itself. */
  run(c: Ctx): Promise<Result | number>;
  /** The text form of the result; default: `key: value` lines. */
  text?(r: Result, c: Ctx): string | undefined;
};

const has = (o: object, k: string) => Object.hasOwn(o, k);
const str = (v: string | boolean | undefined) => (typeof v === "string" ? v : undefined);
const err = (s: string) => void process.stderr.write(s);

function table(rows: Result[], cols: string[]): string {
  if (!rows.length) return "";
  const cell = (v: unknown) => (v === null || v === undefined ? "-" : String(v));
  const w = cols.map((c) => Math.max(c.length, ...rows.map((r) => cell(r[c]).length)));
  const line = (vals: string[]) => vals.map((v, i) => v.padEnd(w[i]!)).join("  ").trimEnd();
  return [line(cols.map((c) => c.toUpperCase())), ...rows.map((r) => line(cols.map((c) => cell(r[c]))))].join("\n");
}

const lines = (r: Result) =>
  Object.entries(r)
    .filter(([, v]) => v !== undefined)
    .map(([k, v]) => `${k}: ${typeof v === "object" && v !== null ? JSON.stringify(v) : v}`)
    .join("\n");

const machineSel = (c: Ctx, i = 0) => str(c.flags.machine) ?? str(c.flags.target) ?? c.pos[i];
const MACHINE: FlagSpec = { machine: "s", target: "s" };
const machineLine = (r: Result) => `${r.name}  ${r.machine_id}  ${r.size}  ${r.state}`;

function threadSel(c: Ctx, v: string | undefined): string {
  if (v && v !== "last") return v;
  const last = lastChat(c.cfg.url);
  if (!last) throw new OpError("chat.no_last", "name the chat: none was started or sent to from here yet (`cloud-ts chat ls`)", EXIT.usage);
  return last;
}

async function text(v: string): Promise<string> {
  return v === "-" ? (await Bun.stdin.text()).trimEnd() : v;
}

/** Streams the reply to stdout as it arrives (text mode); the newline that ends it comes from `replyText`. */
const stream = (c: Ctx) => (c.json ? undefined : (s: string) => void process.stdout.write(s));

function replyText(r: Result, streamed: boolean): string | undefined {
  const reply = typeof r.reply === "string" ? r.reply : typeof r.partial_reply === "string" ? r.partial_reply : "";
  if (r.timed_out) err(`cloud-ts: timed out; the turn is ${r.state} (cloud-ts chat wait ${r.thread_id})\n`);
  else if (r.state === "failed") err(`cloud-ts: the turn failed: ${r.error}\n`);
  else if (r.state === "permission_waiting") {
    const p = r.permission as { request_id: string; title: string; options: { id: string; label: string }[] };
    err(`cloud-ts: the agent waits on a permission: ${p.title}\n`);
    for (const o of p.options) err(`  cloud-ts chat permission ${r.thread_id} ${p.request_id} ${o.id}    (${o.label})\n`);
  }
  if (streamed) return reply && !reply.endsWith("\n") ? "" : undefined;
  return reply || undefined;
}

function timings(r: Result) {
  const stages = Object.entries((r.stages ?? {}) as Record<string, number>);
  const w = Math.max(...stages.map(([k]) => k.length), 5);
  err(`${"stage".padEnd(w)}  ${"ms".padStart(9)}\n`);
  for (const [k, v] of stages) err(`${k.padEnd(w)}  ${v.toFixed(1).padStart(9)}\n`);
  err(`path: ${r.path ?? "-"}\n`);
}

async function confirm(question: string): Promise<boolean> {
  err(`${question} [y/N] `);
  for await (const line of console) return /^y(es)?$/i.test(line.trim());
  return false;
}

const WAIT: FlagSpec = { wait: "b", w: "=wait", timeout: "s" };

const chatStart: Cmd = {
  spec: {
    ...WAIT,
    prompt: "s",
    p: "=prompt",
    agent: "s",
    harness: "=agent",
    model: "s",
    effort: "s",
    mode: "s",
    machine: "s",
    target: "=machine",
    name: "s",
    size: "s",
    cwd: "s",
    repo: "s",
    ref: "s",
    environment: "s",
    "chat-name": "s",
    project: "s",
    "no-pool": "b",
    timings: "b",
  },
  async run(c) {
    const f = c.flags;
    const given = str(f.prompt) ?? (c.rest?.length ? c.rest.join(" ") : c.pos.length ? c.pos.join(" ") : undefined);
    const prompt = given === undefined ? undefined : await text(given);
    const wait = !!f.wait || !!f.timings;
    const r = await c.ops.chatStart({
      prompt,
      agent: str(f.agent),
      model: str(f.model),
      effort: str(f.effort),
      mode: str(f.mode),
      machine: str(f.machine),
      machine_name: str(f.name),
      size: str(f.size),
      cwd: str(f.cwd),
      repo: str(f.repo),
      ref: str(f.ref),
      environment: str(f.environment),
      title: str(f["chat-name"]),
      project: str(f.project),
      use_pool: f["no-pool"] ? false : undefined,
      wait,
      timeout_s: f.timeout ? seconds(String(f.timeout)) : undefined,
      onText: wait ? stream(c) : undefined,
      onCreated: (t) => setLastChat(c.cfg.url, t.id),
    });
    if (f.timings) timings(r);
    return r;
  },
  text(r, c) {
    if (!("state" in r)) return String(r.thread_id);
    if (!c.quiet) err(`thread ${r.thread_id} on ${r.machine_id}\n`);
    return replyText(r, true);
  },
};

const chat: Record<string, Cmd> = {
  start: chatStart,
  send: {
    spec: WAIT,
    async run(c) {
      const fromRest = c.rest?.length ? c.rest.join(" ") : undefined;
      const words = fromRest === undefined ? c.pos.slice(c.pos.length > 1 ? 1 : 0) : [];
      const given = fromRest ?? words.join(" ");
      if (!given) throw usage("usage: cloud-ts chat send [THREAD|last] TEXT [-w]");
      const thread = threadSel(c, fromRest !== undefined || c.pos.length > 1 ? c.pos[0] : undefined);
      const r = await c.ops.chatSend({
        thread,
        text: await text(given),
        wait: !!c.flags.wait,
        timeout_s: c.flags.timeout ? seconds(String(c.flags.timeout)) : undefined,
        onText: c.flags.wait ? stream(c) : undefined,
      });
      setLastChat(c.cfg.url, String(r.thread_id));
      return r;
    },
    text: (r) => ("state" in r ? replyText(r, true) : `sent to ${r.thread_id}`),
  },
  state: {
    spec: { wait: "s" },
    async run(c) {
      const r = await c.ops.chatState({ thread: threadSel(c, c.pos[0]), wait_s: c.flags.wait ? seconds(String(c.flags.wait), "--wait") : undefined });
      return r;
    },
    text(r) {
      const p = r.permission as { request_id: string; title: string } | undefined;
      const head = `${r.state}${r.state === "failed" ? `: ${r.error}` : p ? `: ${p.title} (${p.request_id})` : ""}`;
      const body = typeof r.reply === "string" ? r.reply : typeof r.partial_reply === "string" ? r.partial_reply : "";
      return body ? `${head}\n${body}` : head;
    },
  },
  wait: {
    spec: { timeout: "s" },
    run: (c) =>
      c.ops.chatState({ thread: threadSel(c, c.pos[0]), wait_s: c.flags.timeout ? seconds(String(c.flags.timeout)) : 900, onText: stream(c) }),
    text: (r) => replyText(r, true),
  },
  last: {
    run: (c) => c.ops.chatState({ thread: threadSel(c, c.pos[0]) }).then((r) => ({ thread_id: r.thread_id, state: r.state, reply: "reply" in r ? r.reply : null })),
    text: (r) => (typeof r.reply === "string" ? r.reply : undefined),
  },
  read: {
    spec: { after: "s", limit: "s", raw: "b" },
    run: (c) =>
      c.ops.chatRead({
        thread: threadSel(c, c.pos[0]),
        after: c.flags.after ? integer(String(c.flags.after), "--after") : undefined,
        limit: c.flags.limit ? integer(String(c.flags.limit), "--limit") : undefined,
        raw: !!c.flags.raw,
      }),
    text(r) {
      const out: string[] = [];
      for (const e of r.events as ({ seq: number; t: string } & Record<string, string>)[]) {
        if (e.t === "user") out.push(`> ${e.text}`);
        else if (e.t === "text") out.push(e.text!);
        else if (e.t === "thinking") out.push(`[thinking] ${e.text}`);
        else if (e.t === "tool") out.push(`[tool ${e.status}] ${e.title}`);
        else if (e.t === "permission") out.push(`[permission ${e.id}] ${e.title}`);
        else if (e.t === "error") out.push(`[error] ${e.message}`);
        else if (e.t === "turn_end") out.push(`[turn ended: ${e.stop}]`);
      }
      return out.join("\n");
    },
  },
  interrupt: {
    run: (c) => c.ops.chatInterrupt({ thread: threadSel(c, c.pos[0]) }),
    text: (r) => `interrupted ${r.thread_id}`,
  },
  permission: {
    async run(c) {
      const p = c.pos.length >= 3 ? c.pos : ["last", ...c.pos];
      if (p.length !== 3) throw usage("usage: cloud-ts chat permission [THREAD|last] REQUEST_ID OPTION_ID");
      return c.ops.chatPermission({ thread: threadSel(c, p[0]), request_id: p[1]!, option_id: p[2]! });
    },
    text: (r) => `answered ${r.request_id} with ${r.option_id}`,
  },
  ls: {
    spec: { limit: "s" },
    run: (c) => c.ops.chatList({ limit: c.flags.limit ? integer(String(c.flags.limit), "--limit") : undefined }),
    text: (r) => table(r.chats as Result[], ["thread_id", "status", "agent", "machine_id", "title"]),
  },
};
const CHAT_ALIAS: Record<string, string> = { new: "start", status: "state", cancel: "interrupt", list: "ls", allow: "permission" };

const one = (fn: (c: Ctx) => Promise<Result>): Cmd => ({ spec: MACHINE, run: fn, text: machineLine });

const snapshot: Cmd = {
  spec: { ...MACHINE, name: "s", size: "s", yes: "b", y: "=yes" },
  async run(c) {
    const [sub, id] = c.pos;
    if (sub === "ls" || sub === "list") return c.ops.snapshotList({ machine: str(c.flags.machine) ?? id });
    if (sub === "restore") {
      if (!id) throw usage("usage: cloud-ts machine snapshot restore SNAPSHOT [--name NAME] [--size SIZE]");
      return c.ops.snapshotRestore({ snapshot: id, name: str(c.flags.name), size: str(c.flags.size) });
    }
    if (sub === "rm" || sub === "delete") {
      if (!id) throw usage("usage: cloud-ts machine snapshot rm SNAPSHOT --yes");
      if (!c.flags.yes) throw usage("deleting a snapshot needs --yes");
      return c.ops.snapshotDelete({ snapshot: id });
    }
    return c.ops.machineSnapshot({ machine: machineSel(c, sub === "new" ? 1 : 0) });
  },
  text: (r) => (r.snapshot_id && !r.deleted ? String(r.snapshot_id) : Array.isArray(r.snapshots) ? table(r.snapshots as Result[], ["id", "machineId", "createdAt"]) : lines(r)),
};

const machine: Record<string, Cmd> = {
  ls: {
    spec: { all: "b" },
    run: (c) => c.ops.machineList({ all: !!c.flags.all }),
    text: (r) => table(r.machines as Result[], ["name", "machine_id", "size", "state", "pooled"]),
  },
  new: {
    spec: { size: "s", name: "s" },
    run: (c) => c.ops.machineCreate({ size: str(c.flags.size), name: str(c.flags.name) ?? c.pos[0] }),
    text: machineLine,
  },
  status: one((c) => c.ops.machineStatus({ machine: machineSel(c) })),
  pause: one((c) => c.ops.machinePause({ machine: machineSel(c) })),
  resume: one((c) => c.ops.machineResume({ machine: machineSel(c) })),
  rm: {
    spec: { ...MACHINE, yes: "b", y: "=yes" },
    async run(c) {
      const m = await c.ops.machine(machineSel(c));
      if (!c.flags.yes) {
        if (c.json || !process.stdin.isTTY) throw usage(`deleting ${m.name} needs --yes`);
        if (!(await confirm(`Delete machine ${m.name} (${m.id}) and everything on it?`))) throw new OpError("cancelled", "nothing was deleted", EXIT.failed);
      }
      return c.ops.machineDelete({ machine: m.id });
    },
    text: (r) => `deleted ${r.name} (${r.machine_id})`,
  },
  exec: {
    spec: { ...MACHINE, cwd: "s" },
    async run(c) {
      if (!c.rest?.length) throw usage("usage: cloud-ts machine exec [NAME|ID] [--cwd DIR] -- COMMAND...");
      const r = await c.ops.machineExec({ machine: machineSel(c), command: c.rest, cwd: str(c.flags.cwd) });
      if (c.json) return r;
      process.stdout.write(r.stdout);
      process.stderr.write(r.stderr);
      return r.exit_code ?? EXIT.failed;
    },
  },
  shell: {
    spec: MACHINE,
    async run(c) {
      const m = await c.ops.machine(machineSel(c));
      if (m.state === "paused") await c.ops.machineResume({ machine: m.id });
      const { shell } = await import("./shell.ts");
      return shell({ baseUrl: c.cfg.url, token: c.cfg.token, machineId: m.id, quiet: c.quiet });
    },
  },
  ssh: {
    spec: { ...MACHINE, print: "b" },
    async run(c) {
      const r = await c.ops.machineSsh({ machine: machineSel(c) });
      if (c.json || c.flags.print) return r;
      const args = ["ssh", "-p", String(r.port)];
      let identity = r.identity_file;
      if (!identity && r.private_key) {
        const { configDir } = await import("./config.ts");
        const { mkdirSync, writeFileSync } = await import("node:fs");
        mkdirSync(`${configDir()}/keys`, { recursive: true, mode: 0o700 });
        identity = `${configDir()}/keys/${r.machine_id}`;
        writeFileSync(identity, r.private_key, { mode: 0o600 });
      }
      if (identity) args.push("-i", identity, "-o", "IdentitiesOnly=yes");
      if (r.proxy_command) args.push("-o", `ProxyCommand=${r.proxy_command}`);
      args.push(`${r.user}@${r.host}`, ...(c.rest ?? []));
      return Bun.spawn(args, { stdin: "inherit", stdout: "inherit", stderr: "inherit" }).exited;
    },
    text: (r) => `ssh -p ${r.port} ${r.user}@${r.host}`,
  },
  resize: {
    spec: { ...MACHINE, size: "s", disk: "s" },
    run: (c) =>
      c.ops.machineResize({ machine: machineSel(c), size: str(c.flags.size), disk_gib: c.flags.disk ? integer(String(c.flags.disk), "--disk") : undefined }),
    text: machineLine,
  },
  rename: {
    spec: { ...MACHINE, name: "s" },
    async run(c) {
      const name = str(c.flags.name) ?? c.pos.at(-1);
      if (name === undefined) throw usage("usage: cloud-ts machine rename [NAME|ID] NEW_NAME");
      const sel = str(c.flags.machine) ?? str(c.flags.target) ?? (c.pos.length > (c.flags.name ? 0 : 1) ? c.pos[0] : undefined);
      return c.ops.machineRename({ machine: sel, name });
    },
    text: machineLine,
  },
  keep: {
    spec: { ...MACHINE, off: "b" },
    run: (c) => c.ops.machineKeep({ machine: machineSel(c), off: !!c.flags.off }),
    text: (r) => `${r.name}  ${r.machine_id}  keep: ${r.keep}`,
  },
  "keep-warm": {
    spec: { ...MACHINE, for: "s", minutes: "s", off: "b" },
    async run(c) {
      const v = c.flags.off ? "default" : (str(c.flags.for) ?? (c.flags.minutes ? (c.flags.minutes === "off" ? "forever" : `${c.flags.minutes}m`) : "forever"));
      const idle_ms = v === "default" ? null : v === "forever" ? 0 : Math.round(seconds(v, "--for") * 1000);
      return c.ops.machineKeepWarm({ machine: machineSel(c), idle_ms });
    },
    text: (r) => `${r.name}  ${r.machine_id}  idle_pause_ms: ${r.idle_pause_ms ?? "default"}`,
  },
  fork: {
    spec: { ...MACHINE, name: "s" },
    run: (c) => c.ops.machineFork({ machine: machineSel(c), name: str(c.flags.name) }),
    text: machineLine,
  },
  snapshot,
  snapshots: { ...snapshot, run: (c) => c.ops.snapshotList({ machine: machineSel(c) }) },
  restore: { ...snapshot, run: (c) => snapshot.run({ ...c, pos: ["restore", ...c.pos] }) },
};
const MACHINE_ALIAS: Record<string, string> = {
  list: "ls",
  create: "new",
  show: "status",
  start: "resume",
  stop: "pause",
  delete: "rm",
  kill: "rm",
  pin: "keep",
  "set-idle-pause": "keep-warm",
  attach: "shell",
};

const top: Record<string, Cmd> = {
  whoami: {
    run: async (c) => ({ ...(await c.ops.whoami()), token: c.cfg.tokenSource }),
    text: (r) => (r.signed_in ? `${r.user_id} (team ${r.team_id}, ${r.role}) on ${r.server}` : `not signed in to ${r.server}`),
  },
  login: {
    spec: { "token-stdin": "b", "no-browser": "b", timeout: "s" },
    async run(c) {
      const url = c.cfg.url;
      const check = async (token: string | undefined) => new Ops(new CloudClient({ baseUrl: url, token })).whoami();
      let token = c.flags["token-stdin"] ? (await Bun.stdin.text()).split("\n")[0]!.trim() : c.cfg.tokenSource === "flag" ? c.cfg.token : undefined;
      if (!token) {
        let start: Awaited<ReturnType<Ops["loginStart"]>>;
        try {
          start = await new Ops(new CloudClient({ baseUrl: url })).loginStart();
        } catch (e) {
          if (!(e instanceof OpError) || e.exit !== EXIT.unavailable) throw e;
          // No accounts on this server: it either takes anyone (local) or wants a token.
          const who = await check(undefined).catch(() => null);
          if (!who?.signed_in)
            throw new OpError("server.unavailable", `${url} has no browser sign-in; pass a token with --token-stdin or --token-file PATH`, EXIT.unavailable);
          saveLogin(url, undefined);
          return { ...who, method: "none", note: "this server needs no sign-in" };
        }
        err(`Open ${start.verificationUrl}\nand enter the code ${start.userCode}\n`);
        if (!c.flags["no-browser"] && process.stderr.isTTY) Bun.spawn([process.platform === "darwin" ? "open" : "xdg-open", start.verificationUrl], { stderr: "ignore", stdout: "ignore" });
        const end = Date.now() + Math.min(start.expiresInMs ?? 600_000, c.flags.timeout ? seconds(String(c.flags.timeout)) * 1000 : Number.POSITIVE_INFINITY);
        const anon = new Ops(new CloudClient({ baseUrl: url }));
        while (!token) {
          if (Date.now() > end) throw new OpError("login.timeout", "the sign-in was not approved in time", EXIT.timeout);
          await Bun.sleep(start.intervalMs ?? 1000);
          token = (await anon.loginPoll(start.deviceCode))?.token;
        }
      }
      const who = await check(token);
      if (!who.signed_in) throw new OpError("auth.required", "the server refused that token", EXIT.auth);
      saveLogin(url, token);
      return { ...who, method: c.flags["token-stdin"] || c.cfg.tokenSource === "flag" ? "token" : "device" };
    },
    text: (r) => `signed in to ${r.server} as ${r.user_id}${r.note ? ` (${r.note})` : ""}`,
  },
  logout: {
    async run(c) {
      let revoked = false;
      if (c.cfg.token) revoked = await c.ops.logoutRemote().then(() => true, () => false);
      return { server: c.cfg.url, signed_out: true, had_token: clearLogin(c.cfg.url), revoked };
    },
    text: (r) => `signed out of ${r.server}`,
  },
  env: {
    async run(c) {
      if (c.pos[0] && c.pos[0] !== "ls" && c.pos[0] !== "list") throw usage("usage: cloud-ts env ls");
      return c.ops.environmentList();
    },
    text: (r) => table(r.environments as Result[], ["id", "name"]),
  },
  mcp: {
    async run(c) {
      const m = await import("../../../packages/client/src/mcp.ts");
      if (c.pos[0] === "tools") return { tools: m.MCP_TOOLS.map(({ run: _r, ...t }) => t) };
      if (c.pos[0] === "call") {
        if (!c.pos[1]) throw usage("usage: cloud-ts mcp call TOOL [JSON]");
        let a: unknown = {};
        try {
          a = JSON.parse(c.pos[2] ?? "{}");
        } catch {
          throw usage("the tool's arguments must be JSON");
        }
        const r = await m.callTool(c.ops, c.pos[1], a);
        process.stdout.write(`${r.content[0]!.text}\n`);
        return r.isError ? EXIT.failed : EXIT.ok;
      }
      if (c.pos.length) throw usage("usage: cloud-ts mcp [tools | call TOOL [JSON]]");
      const { serveStdio } = await import("./mcp-stdio.ts");
      await serveStdio(c.ops);
      return EXIT.ok;
    },
    text: (r) => (r.tools as { name: string; description: string }[]).map((t) => `${t.name}\n    ${t.description}`).join("\n"),
  },
};

const TOP_ALIAS: Record<string, string[]> = {
  "start-chat": ["chat", "start"],
  chats: ["chat", "ls"],
  machines: ["machine", "ls"],
  ls: ["machine", "ls"],
  exec: ["machine", "exec"],
  shell: ["machine", "shell"],
  ssh: ["machine", "ssh"],
  vm: ["machine"],
  cloud: [],
};

function route(argv: string[]): { cmd: Cmd; args: string[]; topic: string } {
  let args = [...argv];
  while (args[0] !== undefined && has(TOP_ALIAS, args[0])) args = [...TOP_ALIAS[args[0]]!, ...args.slice(1)];
  const [group, verb, ...more] = args;
  if (group === "chat") {
    const v = verb !== undefined ? (CHAT_ALIAS[verb] ?? verb) : "";
    if (has(chat, v)) return { cmd: chat[v]!, args: more, topic: "chat" };
    if (verb === undefined || verb === "--help" || verb === "-h") return { cmd: chat.start!, args: ["--help"], topic: "chat" };
    return { cmd: chat.start!, args: args.slice(1), topic: "chat" }; // `chat --prompt …` starts one
  }
  if (group === "machine") {
    const v = verb !== undefined ? (MACHINE_ALIAS[verb] ?? verb) : "";
    if (has(machine, v)) return { cmd: machine[v]!, args: more, topic: "machine" };
    if (verb === undefined || verb.startsWith("-")) return { cmd: machine.ls!, args: ["--help"], topic: "machine" };
    throw usage(`unknown machine command ${verb}; see cloud-ts machine --help`);
  }
  if (group !== undefined && has(top, group)) return { cmd: top[group]!, args: args.slice(1), topic: group };
  throw usage(`unknown command ${group}; see cloud-ts --help`);
}

async function main(argv: string[]): Promise<number> {
  const wantsJson = argv.includes("--json") && (argv.indexOf("--") < 0 || argv.indexOf("--json") < argv.indexOf("--"));
  try {
    const first = argv[0];
    if (first === undefined || first === "help" || first === "--help" || first === "-h") {
      process.stdout.write((await import("./help.ts")).help(first === "help" ? argv[1] : undefined));
      return EXIT.ok;
    }
    if (first === "--version" || first === "version" || first === "-V") {
      process.stdout.write(wantsJson ? `${JSON.stringify({ version: VERSION })}\n` : `cloud-ts ${VERSION}\n`);
      return EXIT.ok;
    }
    const { cmd, args, topic } = route(argv);
    const parsed = parseArgs(args, cmd.spec ?? {});
    if (parsed.flags.help) {
      process.stdout.write((await import("./help.ts")).help(topic));
      return EXIT.ok;
    }
    const cfg = resolve(parsed.flags);
    const ops = new Ops(new CloudClient({ baseUrl: cfg.url, token: cfg.token }));
    const c: Ctx = { ...parsed, ops, cfg, json: !!parsed.flags.json, quiet: !!parsed.flags.quiet };
    const r = await cmd.run(c);
    if (typeof r === "number") return r;
    const { exit, ...out } = r;
    if (c.json) process.stdout.write(`${JSON.stringify(out, null, process.stdout.isTTY ? 2 : undefined)}\n`);
    else {
      const t = cmd.text ? cmd.text(out, c) : lines(out);
      if (t !== undefined) process.stdout.write(`${t}\n`);
    }
    return typeof exit === "number" ? exit : EXIT.ok;
  } catch (e) {
    const o = toOpError(e);
    if (wantsJson) process.stdout.write(`${JSON.stringify({ ok: false, error: { code: o.code, message: o.message, ...(o.details !== undefined ? { details: o.details } : {}) } })}\n`);
    err(`cloud-ts: ${o.message}\n`);
    return o.exit;
  }
}

// Exit once stdout has drained, so piped output is never cut short and no idle socket holds the process.
const code = await main(process.argv.slice(2));
process.stdout.write("", () => process.exit(code));

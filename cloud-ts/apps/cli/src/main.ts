#!/usr/bin/env bun
import { CloudClient, CloudError } from "../../../packages/client/src/index.ts";
import { EXIT, OpError, Ops, toOpError } from "../../../packages/client/src/ops.ts";
import { type FlagSpec, integer, MULTI_SEP, type Parsed, parseArgs, seconds, usage } from "./args.ts";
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

const firstLine = (s: string) => s.split("\n")[0]!.trim();
/** A secret from a file (never from an argument, which other processes can read). */
const secretFile = async (path: string | undefined) => (path === undefined ? undefined : firstLine(await Bun.file(path).text()));

// Some calls need the person and not a token acting for them (a new team, a new token, approving
// a sign-in). `--email` with a password signs in for that one command and signs out again.
const PERSON: FlagSpec = { email: "s", "password-stdin": "b", "password-file": "s" };

async function password(c: Ctx): Promise<string> {
  const file = await secretFile(str(c.flags["password-file"]));
  const pw = file ?? (c.flags["password-stdin"] ? firstLine(await Bun.stdin.text()) : process.env.CLOUD_TS_PASSWORD);
  if (!pw) throw usage("pass the password with --password-stdin, --password-file PATH or CLOUD_TS_PASSWORD");
  return pw;
}

async function session(c: Ctx, o: { signup?: boolean; name?: string } = {}) {
  const { passwordSession } = await import("../../../packages/client/src/auth.ts");
  try {
    return await passwordSession({ baseUrl: c.cfg.url, email: String(c.flags.email), password: await password(c), ...o });
  } catch (e) {
    if (e instanceof CloudError && e.status === 401) throw new OpError("auth.wrong_password", e.message, EXIT.auth);
    if (e instanceof CloudError && e.status === 404) throw new OpError("server.unavailable", `${c.cfg.url} has no accounts`, EXIT.unavailable);
    throw e;
  }
}

/** Runs `fn` as the person when `--email` is given (in `--team`, when named), else with the saved token. */
async function asPerson<T>(c: Ctx, fn: (ops: Ops) => Promise<T>): Promise<T> {
  if (!c.flags.email) return fn(c.ops);
  const s = await session(c);
  try {
    const team = str(c.flags.team);
    const teamId = team ? (await new Ops(s.client()).team(team)).team_id : undefined;
    return await fn(new Ops(s.client(teamId)));
  } finally {
    await s.end();
  }
}

/** A sign-in with a password: the session approves a device code of its own, which yields the API token to save. */
async function passwordLogin(c: Ctx, o: { signup?: boolean; name?: string } = {}): Promise<string> {
  const s = await session(c, o);
  try {
    const person = new Ops(s.client());
    const team = str(c.flags.team);
    const teamId = team ? (await person.team(team)).team_id : undefined;
    const anon = new Ops(new CloudClient({ baseUrl: c.cfg.url }));
    const start = await anon.loginStart();
    await person.loginApprove({ user_code: start.userCode, team: teamId });
    const got = await anon.loginPoll(start.deviceCode);
    if (!got) throw new OpError("login.failed", "the server did not hand out a token");
    return got.token;
  } finally {
    await s.end();
  }
}

/** `--env K=V` (repeatable) as an object. */
function envVars(v: string | boolean | undefined): Record<string, string> | undefined {
  if (typeof v !== "string") return undefined;
  const out: Record<string, string> = {};
  for (const kv of v.split(MULTI_SEP)) {
    const i = kv.indexOf("=");
    if (i <= 0) throw usage(`--env takes NAME=VALUE, not ${kv}`);
    out[kv.slice(0, i)] = kv.slice(i + 1);
  }
  return out;
}

const when = (ms: unknown) => (typeof ms === "number" ? new Date(ms).toISOString().slice(0, 19).replace("T", " ") : "-");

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
    env: "=environment",
    "git-token-file": "s",
    "github-token-file": "s",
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
      git_token: await secretFile(str(f["git-token-file"])),
      github_token: await secretFile(str(f["github-token-file"])),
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
    spec: { ...WAIT, steer: "b" },
    async run(c) {
      const fromRest = c.rest?.length ? c.rest.join(" ") : undefined;
      const words = fromRest === undefined ? c.pos.slice(c.pos.length > 1 ? 1 : 0) : [];
      const given = fromRest ?? words.join(" ");
      if (!given) throw usage("usage: cloud-ts chat send [THREAD|last] TEXT [-w]");
      const thread = threadSel(c, fromRest !== undefined || c.pos.length > 1 ? c.pos[0] : undefined);
      const r = await c.ops.chatSend({
        thread,
        text: await text(given),
        steer: !!c.flags.steer,
        wait: !!c.flags.wait,
        timeout_s: c.flags.timeout ? seconds(String(c.flags.timeout)) : undefined,
        onText: c.flags.wait ? stream(c) : undefined,
      });
      setLastChat(c.cfg.url, String(r.thread_id));
      return r;
    },
    text: (r) => ("state" in r ? replyText(r, true) : `sent to ${r.thread_id}`),
  },
  config: {
    spec: { model: "s", m: "=model", effort: "s", mode: "s", set: "s" },
    async run(c) {
      const set = str(c.flags.set);
      if (set !== undefined && !set.includes("=")) throw usage("--set takes ID=VALUE");
      return c.ops.chatConfig({
        thread: threadSel(c, c.pos[0]),
        model: str(c.flags.model),
        effort: str(c.flags.effort),
        mode: str(c.flags.mode),
        config: set === undefined ? undefined : { [set.slice(0, set.indexOf("="))]: set.slice(set.indexOf("=") + 1) },
      });
    },
    text: (r) => `${r.thread_id}  model ${r.model ?? "-"}  effort ${r.effort ?? "-"}  mode ${r.mode ?? "-"}`,
  },
  answer: {
    spec: { decline: "b", cancel: "b", content: "s" },
    async run(c) {
      const p = c.pos.length >= 2 ? c.pos : ["last", ...c.pos];
      if (p.length !== 2) throw usage("usage: cloud-ts chat answer [THREAD|last] REQUEST_ID [--content JSON | --decline | --cancel]");
      let content: Record<string, unknown> | undefined;
      if (c.flags.content !== undefined) {
        try {
          content = JSON.parse(String(c.flags.content)) as Record<string, unknown>;
        } catch {
          throw usage("--content must be a JSON object of field key to value");
        }
      }
      return c.ops.chatAnswer({ thread: threadSel(c, p[0]), request_id: p[1]!, action: c.flags.cancel ? "cancel" : c.flags.decline ? "decline" : "accept", content });
    },
    text: (r) => `answered ${r.request_id}: ${r.action}`,
  },
  unqueue: {
    async run(c) {
      const p = c.pos.length >= 2 ? c.pos : ["last", ...c.pos];
      if (p.length !== 2) throw usage("usage: cloud-ts chat unqueue [THREAD|last] PROMPT_ID");
      return c.ops.chatUnqueue({ thread: threadSel(c, p[0]), prompt_id: p[1]! });
    },
    text: (r) => `dropped ${r.prompt_id}`,
  },
  state: {
    spec: { wait: "s" },
    async run(c) {
      const r = await c.ops.chatState({ thread: threadSel(c, c.pos[0]), wait_s: c.flags.wait ? seconds(String(c.flags.wait), "--wait") : undefined });
      return r;
    },
    text(r) {
      const p = r.permission as { request_id: string; title: string } | undefined;
      const q = r.question as { request_id: string; message: string } | undefined;
      const head = `${r.state}${r.state === "failed" ? `: ${r.error}` : p ? `: ${p.title} (${p.request_id})` : q ? `: ${q.message} (${q.request_id})` : ""}`;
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
  cd: {
    spec: { repo: "s", ref: "s", prompt: "s", p: "=prompt", update: "b", "git-token-file": "s" },
    async run(c) {
      const repo = str(c.flags.repo) ?? c.pos.at(-1);
      if (!repo) throw usage("usage: cloud-ts chat cd [THREAD|last] REPO [--ref REF] [--prompt TEXT] [--update]");
      const thread = threadSel(c, c.pos.length > (c.flags.repo ? 0 : 1) ? c.pos[0] : undefined);
      const r = await c.ops.chatCd({
        thread,
        repo,
        ref: str(c.flags.ref),
        prompt: str(c.flags.prompt),
        update: c.flags.update ? true : undefined,
        git_token: await secretFile(str(c.flags["git-token-file"])),
      });
      setLastChat(c.cfg.url, r.thread_id);
      return r;
    },
    text: (r) => `${r.cwd}  ${String(r.head).slice(0, 12)}${r.branch ? `  ${r.branch}` : ""}${r.reused ? "  (reused)" : ""}`,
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
    return c.ops.machineSnapshot({ machine: machineSel(c, sub === "new" ? 1 : 0), name: str(c.flags.name) });
  },
  text: (r) =>
    Array.isArray(r.snapshots)
      ? table((r.snapshots as Result[]).map((x) => ({ ...x, created: when(x.created_at) })), ["snapshot_id", "name", "machine_id", "size", "created"])
      : r.deleted
        ? `deleted ${r.snapshot_id}`
        : r.new_machine
          ? machineLine(r)
          : String(r.snapshot_id),
};

const machine: Record<string, Cmd> = {
  ls: {
    spec: { all: "b" },
    run: (c) => c.ops.machineList({ all: !!c.flags.all }),
    text: (r) => table(r.machines as Result[], ["name", "machine_id", "size", "state", "pooled"]),
  },
  new: {
    spec: { size: "s", name: "s", snapshot: "s" },
    run: (c) =>
      c.flags.snapshot
        ? c.ops.snapshotRestore({ snapshot: String(c.flags.snapshot), size: str(c.flags.size), name: str(c.flags.name) ?? c.pos[0] })
        : c.ops.machineCreate({ size: str(c.flags.size), name: str(c.flags.name) ?? c.pos[0] }),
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
    spec: { ...MACHINE, print: "b", ttl: "s" },
    async run(c) {
      const m = await c.ops.machine(machineSel(c));
      if (m.state === "paused") await c.ops.machineResume({ machine: m.id });
      const r = await c.ops.machineSsh({ machine: m.id, ttl_s: c.flags.ttl ? seconds(String(c.flags.ttl), "--ttl") : undefined });
      const { writeSshConfig } = await import("./ssh.ts");
      const config = writeSshConfig(r, c.cfg, str(c.flags["token-file"]));
      // The key stays in the config folder; the answer only says how to use it.
      const out = { machine_id: r.machine_id, host: r.host, user: r.user, expires_at: r.expires_at, config, command: `ssh -F ${config} ${r.host}`, via: r.via };
      if (c.json || c.flags.print) return out;
      return Bun.spawn(["ssh", "-F", config, r.host, ...(c.rest ?? [])], { stdin: "inherit", stdout: "inherit", stderr: "inherit" }).exited;
    },
    text: (r) => String(r.command),
  },
  // What ssh runs as its ProxyCommand: stdin/stdout to the machine's sshd, or to a port on it.
  "ssh-proxy": {
    spec: MACHINE,
    async run(c) {
      const id = machineSel(c);
      if (!id) throw usage("usage: cloud-ts machine ssh-proxy MACHINE_ID [PORT]");
      const { sshProxy } = await import("./ssh.ts");
      return sshProxy({ baseUrl: c.cfg.url, token: c.cfg.token, machineId: id, port: c.pos[1] ? integer(c.pos[1], "the port") : undefined });
    },
  },
  forward: {
    spec: MACHINE,
    async run(c) {
      // `forward [NAME] LOCAL:REMOTE`; LOCAL 0 picks a free port.
      const spec = c.pos.at(-1) ?? "";
      const m = /^(\d+):(\d+)$/.exec(spec);
      if (!m) throw usage("usage: cloud-ts machine forward [NAME|ID] LOCAL_PORT:REMOTE_PORT");
      const machine = await c.ops.machine(str(c.flags.machine) ?? (c.pos.length > 1 ? c.pos[0] : undefined));
      if (machine.state === "paused") await c.ops.machineResume({ machine: machine.id });
      const { forward } = await import("./ssh.ts");
      return forward({
        baseUrl: c.cfg.url,
        token: c.cfg.token,
        machineId: machine.id,
        local: Number(m[1]),
        remote: Number(m[2]),
        onListening: (port) => void process.stdout.write(c.json ? `${JSON.stringify({ machine_id: machine.id, local_port: port, remote_port: Number(m[2]) })}\n` : `127.0.0.1:${port} -> ${machine.name}:${m[2]}\n`),
      });
    },
  },
  files: {
    spec: { ...MACHINE, recursive: "b", r: "=recursive", overwrite: "b", append: "b", base64: "b", "max-bytes": "s", out: "s", o: "=out", from: "s" },
    async run(c) {
      const [sub, a, b] = c.pos;
      const machine = str(c.flags.machine) ?? str(c.flags.target);
      const need = (v: string | undefined, u: string) => {
        if (v === undefined) throw usage(`usage: cloud-ts machine files ${u} --machine NAME`);
        return v;
      };
      switch (sub) {
        case "ls":
        case "list":
          return c.ops.fileList({ machine, path: a ?? "" });
        case "stat":
          return c.ops.fileStat({ machine, path: need(a, "stat PATH") });
        case "cat":
        case "read": {
          const path = need(a, "cat PATH");
          if (c.json) return c.ops.fileRead({ machine, path, encoding: c.flags.base64 ? "base64" : "utf8", max_bytes: c.flags["max-bytes"] ? integer(String(c.flags["max-bytes"]), "--max-bytes") : undefined });
          process.stdout.write(await c.ops.fileBytes({ machine, path }));
          return EXIT.ok;
        }
        case "get":
        case "download": {
          const path = need(a, "get PATH [LOCAL_PATH]");
          const dest = str(c.flags.out) ?? b ?? path.split("/").pop()!;
          const bytes = await c.ops.fileBytes({ machine, path });
          await Bun.write(dest, bytes);
          return { path, saved_to: dest, size: bytes.length };
        }
        case "put":
        case "write":
        case "upload": {
          // `put REMOTE_PATH` reads stdin; `put LOCAL_PATH REMOTE_PATH` (or --from LOCAL) sends a file.
          const local = str(c.flags.from) ?? (b !== undefined ? a : undefined);
          const path = need(b ?? a, "put [LOCAL_PATH] REMOTE_PATH");
          const content = local !== undefined ? new Uint8Array(await Bun.file(local).arrayBuffer()) : new Uint8Array(await Bun.stdin.bytes());
          return c.ops.fileWrite({ machine, path, content, append: !!c.flags.append });
        }
        case "mkdir":
          return c.ops.fileMkdir({ machine, path: need(a, "mkdir PATH") });
        case "rm":
        case "delete":
          return c.ops.fileDelete({ machine, path: need(a, "rm PATH [--recursive]"), recursive: !!c.flags.recursive });
        case "mv":
        case "rename":
          return c.ops.fileRename({ machine, from: need(a, "mv FROM TO"), to: need(b, "mv FROM TO"), overwrite: !!c.flags.overwrite });
      }
      throw usage("usage: cloud-ts machine files ls [PATH] | stat PATH | cat PATH | get PATH [LOCAL] | put [LOCAL] PATH | mkdir PATH | rm PATH | mv FROM TO  [--machine NAME]");
    },
    text(r) {
      if (Array.isArray(r.entries)) return table(r.entries as Result[], ["type", "size", "name"]);
      return lines(r);
    },
  },
  term: {
    spec: MACHINE,
    async run(c) {
      const [sub, id] = c.pos;
      const machine = str(c.flags.machine) ?? str(c.flags.target);
      if (sub === undefined || sub === "ls" || sub === "list") return c.ops.terminalList({ machine });
      if (sub === "kill" && id) return c.ops.terminalKill({ machine, terminal: id });
      throw usage("usage: cloud-ts machine term ls | kill TERMINAL_ID  [--machine NAME]");
    },
    text: (r) => (Array.isArray(r.terminals) ? table(r.terminals as Result[], ["terminal_id", "command", "cwd", "viewers", "exited"]) : lines(r)),
  },
  resize: {
    spec: { ...MACHINE, size: "s" },
    run: (c) => {
      // `resize SIZE`, `resize NAME SIZE` or `resize [NAME] --size SIZE`.
      const size = str(c.flags.size) ?? c.pos.at(-1);
      const sel = str(c.flags.machine) ?? str(c.flags.target) ?? (c.pos.length > (c.flags.size ? 0 : 1) ? c.pos[0] : undefined);
      return c.ops.machineResize({ machine: sel, size });
    },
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
    spec: { ...MACHINE, off: "b", for: "s" },
    run: (c) => c.ops.machineKeep({ machine: machineSel(c), off: !!c.flags.off, for_s: c.flags.for ? seconds(String(c.flags.for), "--for") : undefined }),
    text: (r) => `${r.name}  ${r.machine_id}  keep: ${r.keep}${r.keep_until ? ` until ${when(r.keep_until)}` : ""}`,
  },
  ttl: {
    spec: { ...MACHINE, off: "b", in: "s" },
    async run(c) {
      const v = c.flags.off ? "off" : (str(c.flags.in) ?? c.pos.at(-1));
      if (v === undefined) throw usage("usage: cloud-ts machine ttl [NAME|ID] DURATION|off");
      const sel = str(c.flags.machine) ?? str(c.flags.target) ?? (c.pos.length > (c.flags.in || c.flags.off ? 0 : 1) ? c.pos[0] : undefined);
      return c.ops.machineTtl({ machine: sel, ttl_s: v === "off" ? null : seconds(v, "the time to live") });
    },
    text: (r) => `${r.name}  ${r.machine_id}  ${r.ttl_at ? `deleted at ${when(r.ttl_at)}` : "no time to live"}`,
  },
  spares: {
    run: (c) => c.ops.spares(),
    text: (r) => table(r.spares as Result[], ["size", "running", "warming", "paused", "want_paused"]),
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
    spec: { ...MACHINE, name: "s", size: "s" },
    run: (c) => c.ops.machineFork({ machine: machineSel(c), name: str(c.flags.name), size: str(c.flags.size) }),
    text: machineLine,
  },
  snapshot,
  snapshots: { ...snapshot, run: (c) => c.ops.snapshotList({ machine: machineSel(c) }) },
  restore: {
    spec: { ...MACHINE, snapshot: "s", "keep-original": "b" },
    async run(c) {
      // `restore SNAPSHOT`, `restore NAME SNAPSHOT` or `restore [NAME] --snapshot SNAPSHOT`.
      const snap = str(c.flags.snapshot) ?? c.pos.at(-1);
      if (!snap) throw usage("usage: cloud-ts machine restore [NAME|ID] SNAPSHOT [--keep-original]");
      const sel = str(c.flags.machine) ?? str(c.flags.target) ?? (c.pos.length > (c.flags.snapshot ? 0 : 1) ? c.pos[0] : undefined);
      return c.ops.machineRestore({ machine: sel, snapshot: snap, keep_original: !!c.flags["keep-original"] });
    },
    text: (r) => `${machineLine(r)}  (from ${r.restored_from}${r.replaced ? `, replaced ${r.replaced}` : ""})`,
  },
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

const whoLine = (r: Result) => `${r.email ?? r.user_id} (team ${r.team_name ?? r.team_id}, ${r.role}) on ${r.server}`;

const top: Record<string, Cmd> = {
  harness: {
    spec: { machine: "s", probe: "s" },
    run: (c) => {
      const [sub] = c.pos;
      if (sub !== undefined && sub !== "ls" && sub !== "list") throw usage("usage: cloud-ts harness ls [--machine NAME|ID] [--probe HARNESS]");
      return c.ops.harnessList({ machine: str(c.flags.machine), probe: str(c.flags.probe) });
    },
    text: (r) =>
      table(
        (r.harnesses as Result[]).map((h) => {
          const o = (h.options ?? {}) as { model?: string; models?: string[]; modes?: string[] };
          return { id: h.id, available: h.available ? "yes" : "no", model: o.model ?? "", models: (o.models ?? []).join(","), modes: (o.modes ?? []).join(","), error: h.error ?? "" };
        }),
        ["id", "available", "model", "models", "modes", "error"],
      ),
  },
  usage: {
    spec: { thread: "s", machine: "s", by: "s", since: "s", rows: "b" },
    run: (c) =>
      c.ops.modelUsage({
        thread: str(c.flags.thread),
        machine: str(c.flags.machine),
        group_by: str(c.flags.by),
        since_ms: c.flags.since ? Date.now() - seconds(String(c.flags.since), "--since") * 1000 : undefined,
        rows: !!c.flags.rows,
      }),
    text: (r) =>
      [`requests: ${r.requests}  input: ${r.input_tokens}  output: ${r.output_tokens}  cache read: ${r.cache_read_tokens}  cache write: ${r.cache_write_tokens}`, table(r.groups as Result[], ["key", "requests", "input_tokens", "output_tokens"])]
        .filter(Boolean)
        .join("\n"),
  },
  host: {
    spec: { thread: "s", id: "s", name: "s" },
    async run(c) {
      const [sub] = c.pos;
      if (sub === undefined || sub === "ls" || sub === "list") return c.ops.hostList();
      if (sub === "calls") return c.ops.hostCalls({ thread: str(c.flags.thread) });
      if (sub === "serve") {
        // This computer as a host, with the one operation that is safe for any caller: a
        // notification, shown here as a line on stdout. Runs until killed.
        const { serveHost } = await import("../../../packages/client/src/host.ts");
        const say = (o: Result) => void process.stdout.write(c.json ? `${JSON.stringify(o)}\n` : `${Object.values(o).join("  ")}\n`);
        const h = serveHost(new CloudClient({ baseUrl: c.cfg.url, token: c.cfg.token }), {
          hostId: str(c.flags.id),
          name: str(c.flags.name),
          operations: {
            "notification.create": {
              description: "Show a notification on the person's computer",
              params: ["title", "body"],
              handler: (p, call) => {
                say({ event: "notification", thread_id: call.threadId, title: String(p.title ?? ""), body: String(p.body ?? "") });
                return { shown: true };
              },
            },
          },
          onCall: (e) => e.status !== "ok" && say({ event: "refused", operation: e.call.operation, code: e.status }),
        });
        await h.ready;
        say({ event: "serving", host_id: h.hostId, operations: "notification.create" });
        await new Promise<void>((res) => {
          for (const sig of ["SIGINT", "SIGTERM"] as const) process.on(sig, () => res());
        });
        h.stop();
        return EXIT.ok;
      }
      throw usage("usage: cloud-ts host ls | calls [--thread THREAD] | serve [--id ID] [--name NAME]");
    },
    text(r) {
      if (Array.isArray(r.hosts)) return table(r.hosts as Result[], ["host_id", "name", "operations"]);
      if (Array.isArray(r.calls)) return table(r.calls as Result[], ["call_id", "thread_id", "operation", "status", "ms"]);
      return lines(r);
    },
  },
  move: {
    spec: { cwd: "s", agent: "s", session: "s", home: "s", "host-id": "s", title: "s", prompt: "s", size: "s", machine: "s", model: "s", checkpoint: "b", force: "b", interrupt: "b" },
    async run(c) {
      const [sub, id] = c.pos;
      const f = c.flags;
      if (sub === undefined || sub === "ls" || sub === "list") return c.ops.moveList();
      const mv = await import("../../../packages/client/src/move.ts");
      const { moveView } = await import("../../../packages/client/src/ops.ts");
      const client = new CloudClient({ baseUrl: c.cfg.url, token: c.cfg.token });
      try {
        if (sub === "to-cloud" || sub === "up") {
          // A local harness session (stop it first), or a chat that has been in Cloud before.
          const agent = str(f.agent);
          const session = str(f.session);
          if (!id && !(agent && session)) throw usage("usage: cloud-ts move to-cloud (CHAT | --agent claude|codex --session SESSION_ID [--cwd DIR]) [--prompt TEXT] [--size SIZE] [--checkpoint]");
          const target = id ?? { cwd: str(f.cwd) ?? process.cwd(), agent: agent as "claude", agentSessionId: session!, title: str(f.title), home: str(f.home), hostId: str(f["host-id"]) };
          const r = await mv.moveToCloud(client, target, {
            activate: !f.checkpoint,
            size: str(f.size) as undefined,
            machineId: str(f.machine),
            model: str(f.model),
            prompt: str(f.prompt),
            home: str(f.home),
            hostId: str(f["host-id"]),
          });
          if (r.thread) setLastChat(c.cfg.url, r.thread.id);
          return { ...moveView(r.chat), machine_id: r.thread?.machineId ?? null, cwd: r.thread?.cwd ?? null, skipped: r.skipped, bundle_bytes: r.bundleBytes };
        }
        if (sub === "back" || sub === "down") {
          if (!id) throw usage("usage: cloud-ts move back CHAT|THREAD [--cwd DIR] [--force] [--interrupt]");
          const r = await mv.bringBack(client, id === "last" ? threadSel(c, undefined) : id, { cwd: str(f.cwd), home: str(f.home), force: !!f.force, interrupt: !!f.interrupt });
          return { ...moveView(r.chat), cwd: r.cwd, backup_ref: r.backupRef, transcript: r.transcript };
        }
      } catch (e) {
        if (e instanceof mv.MoveError) throw new OpError(`move.${e.code}`, e.message, EXIT.failed);
        throw e;
      }
      throw usage("usage: cloud-ts move ls | to-cloud … | back CHAT|THREAD");
    },
    text: (r) => (Array.isArray(r.chats) ? table(r.chats as Result[], ["chat_id", "place", "agent", "thread_id", "local_cwd"]) : lines(r)),
  },
  whoami: {
    run: async (c) => ({ ...(await c.ops.whoami()), token: c.cfg.tokenSource }),
    text: (r) => (r.signed_in ? whoLine(r) : `not signed in to ${r.server}`),
  },
  login: {
    spec: { ...PERSON, "token-stdin": "b", "no-browser": "b", timeout: "s", device: "b", team: "s", approve: "s" },
    async run(c) {
      const url = c.cfg.url;
      const check = async (token: string | undefined) => new Ops(new CloudClient({ baseUrl: url, token })).whoami();
      if (c.flags.approve) {
        // Approve a code another terminal (or machine) shows: the person signs in here for this one call.
        if (!c.flags.email) throw usage("usage: cloud-ts login --approve CODE --email EMAIL --password-stdin [--team TEAM]");
        return asPerson(c, (person) => person.loginApprove({ user_code: String(c.flags.approve) }));
      }
      let token = c.flags["token-stdin"] ? firstLine(await Bun.stdin.text()) : c.cfg.tokenSource === "flag" ? c.cfg.token : undefined;
      let method = "token";
      if (!token && c.flags.email) {
        token = await passwordLogin(c);
        method = "password";
      }
      if (!token) {
        // A server that takes anyone (a local one with no token set) needs no sign-in; --device asks for an account anyway.
        const open = c.flags.device ? null : await check(undefined).catch(() => null);
        if (open?.signed_in) {
          saveLogin(url, undefined);
          return { ...open, method: "none", note: "this server needs no sign-in" };
        }
        const anon = new Ops(new CloudClient({ baseUrl: url }));
        let start: Awaited<ReturnType<Ops["loginStart"]>>;
        try {
          start = await anon.loginStart();
        } catch (e) {
          if (!(e instanceof OpError) || e.exit !== EXIT.unavailable) throw e;
          throw new OpError("server.unavailable", `${url} has no browser sign-in; pass a token with --token-stdin or --token-file PATH`, EXIT.unavailable);
        }
        err(`Open ${start.verificationUrl}\nand check that it shows the code ${start.userCode}\n`);
        if (!c.flags["no-browser"] && process.stderr.isTTY) Bun.spawn([process.platform === "darwin" ? "open" : "xdg-open", start.verificationUrl], { stderr: "ignore", stdout: "ignore" });
        const end = Date.now() + Math.min(start.expiresInSec * 1000, c.flags.timeout ? seconds(String(c.flags.timeout)) * 1000 : Number.POSITIVE_INFINITY);
        const every = Math.max(100, Number(process.env.CLOUD_TS_LOGIN_POLL_MS) || start.intervalSec * 1000);
        while (!token) {
          if (Date.now() > end) throw new OpError("login.timeout", "the sign-in was not approved in time", EXIT.timeout);
          await Bun.sleep(every);
          token = (await anon.loginPoll(start.deviceCode))?.token;
        }
        method = "device";
      }
      const who = await check(token);
      if (!who.signed_in) throw new OpError("auth.required", "the server refused that token", EXIT.auth);
      saveLogin(url, token);
      return { ...who, method };
    },
    text: (r) => (r.approved ? `approved ${r.user_code}` : `signed in to ${r.server} as ${r.email ?? r.user_id}${r.note ? ` (${r.note})` : ""}`),
  },
  signup: {
    spec: { ...PERSON, name: "s", team: "s" },
    async run(c) {
      if (!c.flags.email) throw usage("usage: cloud-ts signup --email EMAIL [--name NAME] --password-stdin");
      const token = await passwordLogin(c, { signup: true, name: str(c.flags.name) });
      const who = await new Ops(new CloudClient({ baseUrl: c.cfg.url, token })).whoami();
      saveLogin(c.cfg.url, token);
      return { ...who, method: "signup" };
    },
    text: (r) => `signed up and in to ${r.server} as ${r.email ?? r.user_id}`,
  },
  logout: {
    async run(c) {
      // Revoke the saved token on the server too, so a copy of it stops working.
      const revoked = c.cfg.token ? await c.ops.logoutRemote().catch(() => false) : false;
      return { server: c.cfg.url, signed_out: true, had_token: clearLogin(c.cfg.url), revoked };
    },
    text: (r) => `signed out of ${r.server}`,
  },
  token: {
    spec: { ...PERSON, name: "s", days: "s", "no-expiry": "b", team: "s", yes: "b", y: "=yes" },
    async run(c) {
      const [sub, id] = c.pos;
      if (sub === undefined || sub === "ls" || sub === "list") return asPerson(c, (o) => o.tokenList());
      if (sub === "create" || sub === "new") {
        const days = c.flags["no-expiry"] ? null : c.flags.days ? integer(String(c.flags.days), "--days") : undefined;
        return asPerson(c, (o) => o.tokenCreate({ name: str(c.flags.name) ?? id, expires_in_days: days }));
      }
      if (sub === "revoke" || sub === "rm") {
        if (!id) throw usage("usage: cloud-ts token revoke TOKEN_ID|NAME");
        return asPerson(c, (o) => o.tokenRevoke({ token: id }));
      }
      throw usage("usage: cloud-ts token ls | create [NAME] [--days N | --no-expiry] [--team TEAM] --email EMAIL --password-stdin | revoke TOKEN_ID|NAME");
    },
    text: (r) =>
      Array.isArray(r.tokens)
        ? table((r.tokens as Result[]).map((t) => ({ ...t, expires: when(t.expires_at) })), ["token_id", "name", "team_id", "hint", "expires"])
        : r.revoked
          ? `revoked ${r.token_id}`
          : String(r.token),
  },
  team: {
    spec: { ...PERSON, user: "s", invite: "s", role: "s", team: "s" },
    async run(c) {
      const [sub, ...rest] = c.pos;
      if (sub === undefined || sub === "ls" || sub === "list") return asPerson(c, (o) => o.teamList());
      if (sub === "create" || sub === "new") {
        if (!rest[0]) throw usage("usage: cloud-ts team create NAME --email EMAIL --password-stdin");
        const made = { ...c, flags: { ...c.flags, team: false } }; // a new team is not made inside another
        return asPerson(made, (o) => o.teamCreate({ name: rest.join(" ") }));
      }
      const named = str(c.flags.team);
      if (sub === "members") return c.ops.teamMembers({ team: named ?? rest[0] });
      if (sub === "add" || sub === "invite") {
        if (!c.flags.user && !c.flags.invite) throw usage("usage: cloud-ts team add [TEAM] (--user USER_ID | --invite EMAIL) [--role admin|member]");
        return c.ops.teamAdd({ team: named ?? rest[0], user: str(c.flags.user), email: str(c.flags.invite), role: str(c.flags.role) });
      }
      if (sub === "remove" || sub === "rm") {
        const user = str(c.flags.user) ?? rest.at(-1);
        if (!user) throw usage("usage: cloud-ts team remove [TEAM] USER_ID");
        return c.ops.teamRemove({ team: named ?? (rest.length > (c.flags.user ? 0 : 1) ? rest[0] : undefined), user });
      }
      throw usage("usage: cloud-ts team ls | create NAME | members [TEAM] | add [TEAM] --user ID | remove [TEAM] USER_ID");
    },
    text: (r) =>
      Array.isArray(r.teams)
        ? table(r.teams as Result[], ["team_id", "name", "role", "personal"])
        : Array.isArray(r.members)
          ? [table(r.members as Result[], ["user_id", "email", "role"]), ...(r.invites as Result[]).map((i) => `invited: ${i.email} (${i.role})`)].join("\n")
          : r.created
            ? `${r.name}  ${r.team_id}`
            : lines(r),
  },
  limits: {
    spec: { team: "s", "max-machines": "s", "max-running": "s" },
    async run(c) {
      if (c.pos[0] === undefined || c.pos[0] === "show") return c.ops.limits();
      if (c.pos[0] !== "set" || !c.flags.team) throw usage("usage: cloud-ts limits | limits set --team TEAM_ID [--max-machines N|none] [--max-running N|none]");
      const cap = (k: string) => (c.flags[k] === undefined ? undefined : c.flags[k] === "none" ? null : integer(String(c.flags[k]), `--${k}`));
      return c.ops.limitsSet({ team: String(c.flags.team), max_machines: cap("max-machines"), max_running: cap("max-running") });
    },
    text: (r) => `machines: ${r.machines} of ${r.max_machines ?? "no limit"}\nrunning: ${r.running} of ${r.max_running ?? "no limit"}`,
  },
  env: {
    spec: {
      ...WAIT,
      name: "s",
      repo: "s",
      ref: "s",
      setup: "s",
      "setup-file": "s",
      env: "m",
      unset: "m",
      "git-token-file": "s",
      size: "s",
      spares: "s",
      "fetch-on-start": "b",
      "no-build": "b",
      build: "s",
      since: "s",
      follow: "b",
      f: "=follow",
      yes: "b",
      y: "=yes",
    },
    async run(c) {
      const [sub, id] = c.pos;
      const f = c.flags;
      const timeout_s = f.timeout ? seconds(String(f.timeout)) : undefined;
      const need = (what: string) => {
        if (!id) throw usage(`usage: cloud-ts env ${what}`);
        return id;
      };
      const body = async () => ({
        repo: str(f.repo),
        ref: str(f.ref),
        setup: f["setup-file"] ? await Bun.file(String(f["setup-file"])).text() : str(f.setup),
        env: envVars(f.env),
        git_token: await secretFile(str(f["git-token-file"])),
        size: str(f.size),
        spares: f.spares ? integer(String(f.spares), "--spares") : undefined,
        fetch_on_start: has(f, "fetch-on-start") ? !!f["fetch-on-start"] : undefined,
        wait: !!f.wait,
        timeout_s,
      });
      switch (sub) {
        case undefined:
        case "ls":
        case "list":
          return c.ops.environmentList();
        case "new":
        case "create": {
          const b = await body();
          const name = str(f.name) ?? id;
          if (!name || !b.repo) throw usage("usage: cloud-ts env new NAME --repo REPO [--ref REF] [--setup SCRIPT | --setup-file PATH] [--env K=V]... [--wait]");
          return c.ops.environmentCreate({ ...b, name, repo: b.repo, build: f["no-build"] ? false : undefined });
        }
        case "show":
        case "status":
          return c.ops.environmentGet({ environment: need("show ENV") });
        case "update":
        case "set":
        {
          // Values are never read back, so an update sets the names given and keeps the others.
          const { env, ...b } = await body();
          const unset = typeof f.unset === "string" ? f.unset.split(MULTI_SEP) : undefined;
          return c.ops.environmentUpdate({ ...b, set_env: env, remove_env: unset, environment: need("update ENV [--setup SCRIPT] [--env K=V]... [--unset K]... [--wait]"), name: str(f.name) });
        }
        case "build":
          return c.ops.environmentBuild({ environment: need("build ENV [--wait]"), wait: !!f.wait, timeout_s });
        case "log":
        case "logs": {
          const environment = need("log ENV [--build BUILD_ID] [--follow]");
          let r = await c.ops.environmentBuildLog({ environment, build: str(f.build), since: f.since ? integer(String(f.since), "--since") : undefined });
          if (!f.follow || c.json) return r;
          // Tail a running build: print what is new until it is ready or failed.
          process.stdout.write(r.log);
          while (r.build.status !== "ready" && r.build.status !== "failed") {
            await Bun.sleep(300);
            r = await c.ops.environmentBuildLog({ environment, build: r.build.build_id, since: r.log_offset });
            process.stdout.write(r.log);
          }
          return r.build.status === "failed" ? EXIT.failed : EXIT.ok;
        }
        case "rm":
        case "delete":
          need("rm ENV --yes");
          if (!f.yes) throw usage("deleting an environment needs --yes");
          return c.ops.environmentDelete({ environment: id! });
      }
      throw usage("usage: cloud-ts env ls | new NAME --repo REPO | show ENV | update ENV | build ENV | log ENV | rm ENV --yes");
    },
    text(r) {
      if (Array.isArray(r.environments)) return table((r.environments as Result[]).map((e) => ({ ...e, built: when((e.snapshot as { built_at?: number } | null)?.built_at) })), ["name", "environment_id", "status", "size", "repo", "built"]);
      if (typeof r.log === "string") return r.log.trimEnd();
      if (r.deleted) return `deleted ${r.name} (${r.environment_id})`;
      const b = r.build as { build_id: string; status: string; error: string | null } | null;
      return `${r.name}  ${r.environment_id}  ${r.status ?? b?.status}${b ? `  build ${b.build_id}: ${b.status}${b.error ? ` (${b.error})` : ""}` : ""}${r.timed_out ? "  (timed out)" : ""}`;
    },
  },
  repo: {
    spec: MACHINE,
    async run(c) {
      if (c.pos[0] !== undefined && c.pos[0] !== "ls" && c.pos[0] !== "list") throw usage("usage: cloud-ts repo ls [MACHINE]  (start in one: start-chat --repo; move a chat: chat cd)");
      return c.ops.repoList({ machine: machineSel(c, 1) });
    },
    text: (r) => table((r.repos as Result[]).map((x) => ({ ...x, head: String(x.head ?? "").slice(0, 12) })), ["dir", "branch", "head", "url"]),
  },
  github: {
    spec: { refresh: "b", "return-to": "s", "no-browser": "b", query: "s", q: "=query", installation: "s", "github-token-stdin": "b", "github-token-file": "s" },
    async run(c) {
      const [sub, id] = c.pos;
      const f = c.flags;
      switch (sub) {
        case undefined:
        case "status":
          return c.ops.githubStatus({ refresh: !!f.refresh });
        case "connect": {
          const r = await c.ops.githubConnect({ return_to: str(f["return-to"]) });
          if (!c.json && !f["no-browser"] && process.stderr.isTTY) Bun.spawn([process.platform === "darwin" ? "open" : "xdg-open", r.url], { stderr: "ignore", stdout: "ignore" });
          return r;
        }
        case "disconnect":
          if (!id) throw usage("usage: cloud-ts github disconnect INSTALLATION_ID");
          return c.ops.githubDisconnect({ installation: integer(id, "the installation id") });
        case "repos":
          return c.ops.githubRepos({ query: str(f.query) ?? id, installation: f.installation ? integer(String(f.installation), "--installation") : undefined });
        case "thread":
          return c.ops.githubThread({ thread: threadSel(c, id) });
        case "login": {
          const token = (await secretFile(str(f["github-token-file"]))) ?? (f["github-token-stdin"] ? firstLine(await Bun.stdin.text()) : undefined);
          if (!token) throw usage("usage: cloud-ts github login [THREAD|last] --github-token-stdin | --github-token-file PATH");
          return c.ops.githubThreadLogin({ thread: threadSel(c, id), token });
        }
        case "logout":
          return c.ops.githubThreadLogout({ thread: threadSel(c, id) });
      }
      throw usage("usage: cloud-ts github status | connect | repos [QUERY] | disconnect ID | thread [THREAD] | login [THREAD] | logout [THREAD]");
    },
    text(r) {
      if (typeof r.url === "string") return `Open ${r.url}`;
      if (Array.isArray(r.repos)) return table(r.repos as Result[], ["repo", "private", "default_branch", "can_push"]);
      if (Array.isArray(r.installations))
        return [`configured: ${r.configured}  connected: ${r.connected}${r.app_slug ? `  app: ${r.app_slug}` : ""}`, table(r.installations as Result[], ["installation_id", "account", "account_type", "repository_selection", "suspended"])]
          .filter(Boolean)
          .join("\n");
      return lines(r);
    },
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
  harnesses: ["harness", "ls"],
  machines: ["machine", "ls"],
  ls: ["machine", "ls"],
  exec: ["machine", "exec"],
  shell: ["machine", "shell"],
  ssh: ["machine", "ssh"],
  vm: ["machine"],
  environment: ["env"],
  environments: ["env", "ls"],
  tokens: ["token", "ls"],
  teams: ["team", "ls"],
  gh: ["github"],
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

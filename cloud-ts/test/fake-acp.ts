// A fake ACP agent for tests. By default it answers a prompt with one tool call and the prompt's
// words as agent_message_chunk updates. It speaks what the real adapters speak (checked against
// claude-agent-acp 0.114 and codex-acp 2.12): config options for model, effort and mode,
// session/load and session/resume, permission requests, form elicitations, the steering
// extension, tool calls with diffs and terminal output in `_meta`, plans, usage, commands.
//
// Env:
//   FAKE_ACP_INIT_MS   delay `initialize`
//   FAKE_ACP_HOLD_INIT hold `initialize` while this file exists
//   FAKE_ACP_HOLD_NEW  hold session/new while this file exists
//   FAKE_ACP_HELD_PID  record the held process for release tests
//   FAKE_ACP_STATE     folder where sessions persist across processes (for session/load)
//   FAKE_ACP_FLAGS     comma list: resume (session/resume), steer (_session/steering), noload, wrongid (conflicting load/resume ID),
//                      emptyreply, signedout, interruptload,
//                      noimage, legacy (modes + "model[effort]" model ids, no config options)
//                      ignoreterm (acknowledge SIGTERM but keep waiting when initialization is held)
//   FAKE_ACP_PROFILE   restrict a synthetic store to its saved profile and project on load
//   FAKE_ACP_LOG       append every received method to this file
//   FAKE_ACP_TOOL      a command that session/new (not session/load) starts and leaves running, as a tool server;
//                      the answer waits until it has made the file $TOOL_UP
//
// A prompt starting with "!" scripts the turn: !config, !rich, !perm, !ask, !slow <n>, !crash,
// !run <command> (left running), !parts, !mode <id>, !history, !fail, !model (one model call on its env's route).
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const initMs = Number(process.env.FAKE_ACP_INIT_MS ?? 0);
const flags = new Set((process.env.FAKE_ACP_FLAGS ?? "").split(",").filter(Boolean));
const stateDir = process.env.FAKE_ACP_STATE ?? join(tmpdir(), `fake-acp-${process.ppid}`);
mkdirSync(stateDir, { recursive: true });

type Settings = { model: string; effort: string; mode: string; fast: string };
type Session = { id: string; cwd: string; settings: Settings; prompts: string[]; running: boolean; cancelled: boolean; steered: string[] };
const sessions = new Map<string, Session>();
const defaults = (): Settings => ({ model: "alpha", effort: "medium", mode: "default", fast: "off" });

const MODELS = [
  { value: "alpha", name: "Alpha", description: "The default model" },
  { value: "beta", name: "Beta" },
  { value: "haiku", name: "Haiku" },
];
const EFFORTS = ["low", "medium", "high"];
const MODES = [
  { id: "default", name: "Manual", description: "Always ask" },
  { id: "acceptEdits", name: "Accept edits" },
  { id: "plan", name: "Plan" },
  { id: "bypassPermissions", name: "Bypass permissions" },
];
const COMMANDS = [
  { name: "compact", description: "Summarize the conversation", input: null },
  { name: "review", description: "Review changes", input: { hint: "optional instructions" } },
];

const out = (o: unknown) => process.stdout.write(`${JSON.stringify(o)}\n`);
const update = (sessionId: string, u: Record<string, unknown>) => out({ jsonrpc: "2.0", method: "session/update", params: { sessionId, update: u } });
const text = (sessionId: string, t: string, extra: Record<string, unknown> = {}) => update(sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: t }, ...extra });

// Requests this agent makes of the client.
let nextId = 1000;
const waiting = new Map<number, (m: { result?: any; error?: any }) => void>();
let tools = 0;
/** Answered once the command says that all of it runs: a first prompt that comes sooner finds a tool server still on its way. */
const tool = async () => {
  if (!process.env.FAKE_ACP_TOOL) return;
  const up = join(stateDir, `tool-up-${process.pid}-${++tools}`);
  Bun.spawn(["bash", "-c", process.env.FAKE_ACP_TOOL], { env: { ...process.env, TOOL_UP: up }, stdin: "ignore", stdout: "ignore", stderr: "ignore" });
  while (!existsSync(up)) await Bun.sleep(5);
};
const ask = (method: string, params: unknown) =>
  new Promise<{ result?: any; error?: any }>((res) => {
    const id = nextId++;
    waiting.set(id, res);
    out({ jsonrpc: "2.0", id, method, params });
  });

function configOptions(s: Settings) {
  return [
    { id: "model", name: "Model", category: "model", type: "select", currentValue: s.model, options: MODELS },
    { id: "effort", name: "Effort", category: "thought_level", type: "select", currentValue: s.effort, options: EFFORTS.map((e) => ({ value: e, name: e[0]!.toUpperCase() + e.slice(1) })) },
    { id: "fast", name: "Fast mode", category: "speed", type: "select", currentValue: s.fast, options: [{ value: "off", name: "Off" }, { value: "on", name: "On" }] },
    { id: "mode", name: "Mode", category: "mode", type: "select", currentValue: s.mode, options: MODES.map((m) => ({ value: m.id, name: m.name, description: m.description })) },
  ];
}

/** What session/new, session/load and session/resume say about settings. */
function describe(s: Settings) {
  if (flags.has("legacy"))
    return {
      modes: { currentModeId: s.mode, availableModes: MODES },
      models: {
        currentModelId: `${s.model}[${s.effort}]`,
        availableModels: MODELS.flatMap((m) => EFFORTS.map((e) => ({ modelId: `${m.value}[${e}]`, name: `${m.name} (${e})` }))),
      },
    };
  return { modes: { currentModeId: s.mode, availableModes: MODES }, configOptions: configOptions(s) };
}

const profile = process.env.FAKE_ACP_PROFILE;
const file = (id: string) => join(stateDir, `${id}.json`);
const save = (s: Session) => writeFileSync(file(s.id), JSON.stringify({ cwd: s.cwd, prompts: s.prompts, profile }));

function open(id: string, cwd: string, prompts: string[] = []): Session {
  const s: Session = { id, cwd, settings: defaults(), prompts, running: false, cancelled: false, steered: [] };
  sessions.set(id, s);
  save(s);
  // Real adapters send the commands list a moment after the session exists.
  const commands = () => update(id, { sessionUpdate: "available_commands_update", availableCommands: COMMANDS });
  if (process.env.FAKE_ACP_COMMANDS_MS) setTimeout(commands, Number(process.env.FAKE_ACP_COMMANDS_MS));
  else queueMicrotask(commands);
  return s;
}

async function prompt(s: Session, blocks: any[]): Promise<Record<string, unknown>> {
  const sid = s.id;
  const t: string = blocks.find((b) => b.type === "text")?.text ?? "";
  s.prompts.push(t);
  save(s);
  const [cmd, ...args] = t.startsWith("!") ? t.slice(1).split(" ") : [""];
  switch (cmd) {
    case "config":
      text(sid, `model=${s.settings.model} effort=${s.settings.effort} mode=${s.settings.mode} fast=${s.settings.fast}`);
      break;
    case "previous":
      text(sid, s.prompts.at(-2) ?? "empty");
      break;
    case "history":
      text(sid, `history=${s.prompts.length - 1}`);
      break;
    case "parts":
      text(sid, `images=${blocks.filter((b) => b.type === "image").length} resources=${blocks.filter((b) => b.type === "resource").length} links=${blocks.filter((b) => b.type === "resource_link").length}`);
      break;
    case "mode":
      s.settings.mode = args[0] ?? "plan";
      update(sid, { sessionUpdate: "current_mode_update", currentModeId: s.settings.mode });
      text(sid, "mode changed");
      break;
    case "model": {
      // One model call the way Codex makes it on a provider of its config: the base URL and key of its env.
      const headers: Record<string, string> = { authorization: `Bearer ${process.env.OPENAI_API_KEY}`, "content-type": "application/json" };
      if (process.env.CLOUD_TS_MODEL_ROUTE_THREAD) headers["x-cloud-ts-thread"] = process.env.CLOUD_TS_MODEL_ROUTE_THREAD;
      const r = await fetch(`${process.env.OPENAI_BASE_URL}/responses`, { method: "POST", headers, body: "{}" }).catch(() => null);
      if (r?.ok && process.env.FAKE_ACP_EFFECT) {
        appendFileSync(process.env.FAKE_ACP_EFFECT, "once\n");
        update(sid, { sessionUpdate: "tool_call", toolCallId: "write", title: "Append", status: "completed" });
      }
      // Fill the real machine replay buffer without sleeping between updates.
      if (args[0] === "burst") for (let i = 0; i < 4001; i++) text(sid, "x");
      text(sid, r ? `model ${r.status} ${(await r.text()).slice(0, 200)}` : "model unreachable");
      break;
    }
    case "run":
      Bun.spawn(["bash", "-c", args.join(" ")], { stdin: "ignore", stdout: "ignore", stderr: "ignore" });
      await Bun.sleep(100);
      break;
    case "fail":
      throw { code: -32603, message: "Internal error", data: { message: "usage limit reached" } };
    case "crash":
      text(sid, "about to crash");
      await Bun.sleep(20);
      process.exit(1);
      break;
    case "perm": {
      update(sid, { sessionUpdate: "tool_call", toolCallId: "perm1", title: "Write secret.txt", kind: "edit", status: "pending" });
      const r = await ask("session/request_permission", {
        sessionId: sid,
        toolCall: { toolCallId: "perm1", title: "Write secret.txt", kind: "edit", rawInput: { file_path: "secret.txt" }, locations: [{ path: "secret.txt" }], content: [{ type: "diff", path: "secret.txt", oldText: null, newText: "s3" }] },
        options: [
          { optionId: "allow", name: "Allow", kind: "allow_once" },
          { optionId: "always", name: "Always allow", kind: "allow_always" },
          { optionId: "reject", name: "Reject", kind: "reject_once" },
        ],
      });
      const oc = r.result?.outcome;
      text(sid, `perm:${oc?.outcome === "selected" ? oc.optionId : oc?.outcome}`);
      break;
    }
    case "ask": {
      const r = await ask("elicitation/create", {
        mode: "form",
        sessionId: sid,
        toolCallId: "ask1",
        message: "Which database?",
        requestedSchema: {
          type: "object",
          properties: {
            question_0: { type: "string", title: "Database", oneOf: [{ const: "Postgres", title: "Postgres", description: "Relational" }, { const: "SQLite", title: "SQLite" }] },
            question_0_custom: { type: "string", title: "Other" },
            question_1: { type: "array", title: "Extras", description: "Pick any", items: { anyOf: [{ const: "Cache", title: "Cache" }, { const: "Queue", title: "Queue" }] } },
          },
        },
      });
      text(sid, `ask:${r.result?.action}:${JSON.stringify(r.result?.content ?? null)}`);
      break;
    }
    case "slow": {
      const n = Number(args[0] ?? 20);
      for (let i = 0; i < n && !s.cancelled; i++) {
        text(sid, `tick${i} `);
        for (const st of s.steered.splice(0)) text(sid, `steered:${st} `);
        await Bun.sleep(25);
      }
      if (s.cancelled) return { stopReason: "cancelled" };
      break;
    }
    case "rich": {
      update(sid, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "thinking hard" }, messageId: "m1" });
      update(sid, { sessionUpdate: "plan", entries: [{ content: "Write the file", priority: "high", status: "in_progress" }, { content: "Run it", priority: "medium", status: "pending" }] });
      // An edit, the way claude-agent-acp streams one: start, input, diff, completion.
      update(sid, { _meta: { claudeCode: { toolName: "Edit" } }, toolCallId: "e1", sessionUpdate: "tool_call", name: "Edit", rawInput: {}, status: "pending", title: "Edit", kind: "edit", content: [], locations: [] });
      update(sid, { _meta: { claudeCode: { toolName: "Edit" } }, toolCallId: "e1", sessionUpdate: "tool_call_update", title: "Edit note.txt", rawInput: { file_path: "/w/note.txt", old_string: "one", new_string: "two" }, locations: [{ path: "/w/note.txt" }], content: [{ type: "diff", path: "/w/note.txt", oldText: "one", newText: "two" }] });
      update(sid, { _meta: { claudeCode: { toolName: "Edit", toolResponse: { structuredPatch: [{ lines: ["-one", "+two"] }] } } }, toolCallId: "e1", sessionUpdate: "tool_call_update", locations: [{ path: "/w/note.txt", line: 1 }] });
      update(sid, { _meta: { claudeCode: { toolName: "Edit" } }, toolCallId: "e1", sessionUpdate: "tool_call_update", status: "completed", rawOutput: "updated" });
      // A command with terminal output in `_meta`.
      update(sid, { _meta: { claudeCode: { toolName: "Bash" }, terminal_info: { terminal_id: "b1" } }, toolCallId: "b1", sessionUpdate: "tool_call", name: "Bash", rawInput: {}, status: "pending", title: "Terminal", kind: "execute", content: [{ type: "terminal", terminalId: "b1" }] });
      update(sid, { toolCallId: "b1", sessionUpdate: "tool_call_update", status: "in_progress", title: "echo hi", rawInput: { command: "echo hi" } });
      update(sid, { _meta: { terminal_output: { terminal_id: "b1", data: "hi\n" } }, toolCallId: "b1", sessionUpdate: "tool_call_update" });
      update(sid, { _meta: { terminal_output: { terminal_id: "b1", data: "there\n" } }, toolCallId: "b1", sessionUpdate: "tool_call_update" });
      update(sid, { _meta: { terminal_exit: { terminal_id: "b1", exit_code: 0, signal: null } }, toolCallId: "b1", sessionUpdate: "tool_call_update", status: "completed" });
      // A subagent: its text and tool call name the Task call they run under.
      update(sid, { toolCallId: "task1", sessionUpdate: "tool_call", title: "Explore the repo", kind: "think", status: "in_progress", _meta: { claudeCode: { toolName: "Task" } } });
      text(sid, "sub says hi", { _meta: { claudeCode: { parentToolUseId: "task1" } } });
      update(sid, { toolCallId: "sub-read", sessionUpdate: "tool_call", title: "Read a.ts", kind: "read", status: "completed", content: [{ type: "content", content: { type: "text", text: "file body" } }], _meta: { claudeCode: { toolName: "Read", parentToolUseId: "task1" } } });
      update(sid, { toolCallId: "task1", sessionUpdate: "tool_call_update", status: "completed" });
      update(sid, { sessionUpdate: "plan", entries: [{ content: "Write the file", priority: "high", status: "completed" }, { content: "Run it", priority: "medium", status: "completed" }] });
      update(sid, { sessionUpdate: "session_info_update", title: "A rich turn", updatedAt: "2026-12-01T00:00:00Z" });
      update(sid, { sessionUpdate: "usage_update", used: 1200, size: 200000, cost: { amount: 0.01, currency: "USD" }, _meta: { "_claude/model": "alpha-1" } });
      update(sid, { sessionUpdate: "weird_update", payload: { a: 1 } });
      out({ jsonrpc: "2.0", method: "_fake/notice", params: { sessionId: sid, note: "kept" } });
      text(sid, "rich done", { messageId: "m2" });
      return { stopReason: "end_turn", usage: { inputTokens: 10, outputTokens: 20, cachedReadTokens: 5, totalTokens: 35 }, _meta: { quota: { n: 1 } } };
    }
    default:
      update(sid, { sessionUpdate: "tool_call", toolCallId: "t1", title: "Think", status: "pending" });
      update(sid, { sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed" });
      for (const w of t.split(/(\s+)/).filter(Boolean)) text(sid, w);
  }
  return { stopReason: "end_turn" };
}

function setConfig(s: Session, configId: string, value: string) {
  const opt = configOptions(s.settings).find((o) => o.id === configId);
  if (!opt) throw { code: -32602, message: `unknown config option ${configId}` };
  if (!opt.options.some((o) => o.value === value)) throw { code: -32602, message: `invalid value ${value} for ${configId}` };
  s.settings[configId as keyof Settings] = value;
}

// How this process was started, for a test of a harness's own argv and env: argv after the script, and the names
// (never values) of the model route's variables it has.
if (process.env.FAKE_ACP_LOG)
  appendFileSync(
    process.env.FAKE_ACP_LOG,
    `spawn ${JSON.stringify({ argv: process.argv.slice(2), env: ["OPENAI_BASE_URL", "OPENAI_API_KEY", "CLOUD_TS_MODEL_ROUTE_THREAD"].filter((k) => process.env[k]), thread: process.env.CLOUD_TS_MODEL_ROUTE_THREAD ?? null, base: process.env.OPENAI_BASE_URL ?? null })}\n`,
  );

const hold = process.env.FAKE_ACP_HOLD_INIT;
if (flags.has("ignoreterm") && hold && existsSync(hold)) {
  if (process.env.FAKE_ACP_HELD_PID) writeFileSync(process.env.FAKE_ACP_HELD_PID, String(process.pid));
  process.on("SIGTERM", () => {
    if (process.env.FAKE_ACP_LOG) appendFileSync(process.env.FAKE_ACP_LOG, "SIGTERM\n");
  });
}

async function handle(m: any): Promise<unknown> {
  const p = m.params ?? {};
  if (process.env.FAKE_ACP_LOG) appendFileSync(process.env.FAKE_ACP_LOG, `${m.method}\n`);
  const session = () => {
    const s = sessions.get(p.sessionId);
    if (!s) throw { code: -32002, message: `no session ${p.sessionId}` };
    return s;
  };
  switch (m.method) {
    case "initialize":
      while (hold && existsSync(hold)) await Bun.sleep(5);
      if (initMs) await Bun.sleep(initMs);
      return {
        protocolVersion: 1,
        agentInfo: { name: "fake-acp", title: "Fake", version: "1.2.3" },
        agentCapabilities: {
          loadSession: !flags.has("noload"),
          promptCapabilities: { image: !flags.has("noimage"), embeddedContext: true },
          sessionCapabilities: { close: {}, ...(flags.has("resume") ? { resume: {} } : {}) },
        },
        _meta: flags.has("steer") ? { steering: { supported: true } } : {},
      };
    case "session/new": {
      const gate = process.env.FAKE_ACP_HOLD_NEW;
      if (gate && existsSync(gate)) {
        if (process.env.FAKE_ACP_HELD_PID) writeFileSync(process.env.FAKE_ACP_HELD_PID, String(process.pid));
        while (existsSync(gate)) await Bun.sleep(5);
      }
      await tool();
      out({ jsonrpc: "2.0", method: "auth/status_update", params: { state: "authenticated", accounts: [{ label: "Fake", email: "nobody@example.com" }] } });
      // A session's own env, as claude-agent-acp takes it: logged by name, so a test sees that it arrived.
      const own = (p._meta as { claudeCode?: { options?: { env?: Record<string, string> } } } | undefined)?.claudeCode?.options?.env;
      if (own && process.env.FAKE_ACP_LOG) appendFileSync(process.env.FAKE_ACP_LOG, `session-env ${process.pid} ${Object.keys(own).sort().join(",")}\n`);
      const s = open(`fake-${process.pid}-${sessions.size + 1}`, p.cwd);
      return { sessionId: s.id, ...describe(s.settings) };
    }
    case "session/load":
    case "session/resume": {
      if (!existsSync(file(p.sessionId))) throw { code: -32002, message: `no session ${p.sessionId}` };
      const saved = JSON.parse(readFileSync(file(p.sessionId), "utf8")) as { prompts: string[]; profile?: string; cwd: string };
      if (flags.has("interruptload")) process.exit(1);
      if (flags.has("signedout")) throw { code: -32000, message: "sign in required" };
      if (saved.profile && (saved.profile !== profile || saved.cwd !== p.cwd)) throw { code: -32002, message: "session unavailable in this profile or project" };
      const s = open(p.sessionId, p.cwd, saved.prompts);
      if (m.method === "session/load")
        for (const old of saved.prompts) {
          update(s.id, { sessionUpdate: "user_message_chunk", content: { type: "text", text: old } });
          text(s.id, `replayed:${old}`);
        }
      if (flags.has("emptyreply")) return [];
      if (flags.has("wrongid")) return { ...describe(s.settings), sessionId: "different" };
      return describe(s.settings); // a new process starts from the default settings
    }
    case "session/close":
      sessions.delete(p.sessionId);
      return {};
    case "session/set_config_option": {
      const s = session();
      setConfig(s, p.configId, p.value);
      return { configOptions: configOptions(s.settings) };
    }
    case "session/set_mode": {
      const s = session();
      if (!MODES.some((x) => x.id === p.modeId)) throw { code: -32602, message: `invalid mode ${p.modeId}` };
      s.settings.mode = p.modeId;
      return {};
    }
    case "session/set_model": {
      const s = session();
      const mm = /^(.*)\[(.*)\]$/.exec(p.modelId);
      if (!mm || !MODELS.some((x) => x.value === mm[1]) || !EFFORTS.includes(mm[2]!)) throw { code: -32602, message: `invalid model ${p.modelId}` };
      s.settings.model = mm[1]!;
      s.settings.effort = mm[2]!;
      return {};
    }
    case "_session/steering": {
      if (!flags.has("steer")) throw { code: -32601, message: "method not found" };
      const s = session();
      if (!s.running) return { outcome: "promptRequired" };
      s.steered.push(p.prompt.find((b: any) => b.type === "text")?.text ?? "");
      return { outcome: "injected" };
    }
    case "session/prompt": {
      const s = session();
      // The machine queues prompts itself; two turns at once would be its bug.
      if (s.running) throw { code: -32603, message: "a turn is already running" };
      s.running = true;
      s.cancelled = false;
      try {
        return await prompt(s, p.prompt);
      } finally {
        s.running = false;
      }
    }
    case "session/cancel": {
      const s = sessions.get(p.sessionId);
      if (s) s.cancelled = true;
      return undefined;
    }
    default:
      if (m.id !== undefined) throw { code: -32601, message: `method not found: ${m.method}` };
      return undefined;
  }
}

let buf = "";
const reader = Bun.stdin.stream().getReader();
const dec = new TextDecoder();
for (;;) {
  const { value: chunk, done } = await reader.read();
  if (done) break;
  buf += dec.decode(chunk, { stream: true });
  let i: number;
  while ((i = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, i);
    buf = buf.slice(i + 1);
    if (!line.trim()) continue;
    const m = JSON.parse(line);
    if (m.method === undefined) {
      // An answer to one of our requests.
      waiting.get(m.id)?.(m);
      waiting.delete(m.id);
      continue;
    }
    // Not awaited: a turn runs while cancel, steering and answers keep arriving.
    void handle(m).then(
      (result) => m.id !== undefined && out({ jsonrpc: "2.0", id: m.id, result: result ?? {} }),
      (error) => m.id !== undefined && out({ jsonrpc: "2.0", id: m.id, error: error?.code ? error : { code: -32603, message: String(error?.message ?? error) } }),
    );
  }
}

export {};

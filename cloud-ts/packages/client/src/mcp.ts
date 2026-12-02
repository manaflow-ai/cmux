import { type Ops, toOpError } from "./ops.ts";

// cloud-ts as an MCP server: the tool catalog and a transport-neutral JSON-RPC handler.
// `cloud-ts mcp` (apps/cli) serves it over stdio; the control plane's `mcp` feature serves it
// as streamable HTTP at /mcp. Every tool runs the same Ops function as its CLI command.
// Hand-rolled (no SDK): the server side of MCP is initialize, ping, tools/list and tools/call.

export const MCP_SERVER_NAME = "cloud-ts";
export const MCP_SERVER_VERSION = "0.1.0";
export const MCP_PROTOCOL_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] as const;

type Json = Record<string, unknown>;
type Schema = { type: "object"; properties: Record<string, Json>; required?: string[]; additionalProperties: false };
type Annotations = { title: string; readOnlyHint: boolean; destructiveHint: boolean; idempotentHint: boolean; openWorldHint: boolean };
export type McpTool = {
  name: string;
  description: string;
  inputSchema: Schema;
  annotations: Annotations;
  // biome-ignore lint: arguments are validated against inputSchema before run
  run: (ops: Ops, a: any) => Promise<unknown>;
};

const str = (description: string, extra: Json = {}) => ({ type: "string", description, ...extra });
const int = (description: string, extra: Json = {}) => ({ type: "integer", description, ...extra });
const bool = (description: string) => ({ type: "boolean", description });
const obj = (properties: Record<string, Json>, required: string[] = []): Schema => ({
  type: "object",
  properties,
  ...(required.length ? { required } : {}),
  additionalProperties: false,
});

const machine = str("The machine: its id (m_…) or name from machine_list. May be left out when the caller has exactly one machine.");
const machineOnly = obj({ machine });
const thread = str("The chat: thread_id (th_…) or session_id from chat_start or chat_list.");
const sizeProp = str("Machine size.", { enum: ["sm", "md", "lg", "xl", "2xl"] });
const timeout = int("How long to wait, in seconds. A server may cap it; a wait that runs out answers timed_out: true and the state so far.", {
  minimum: 0,
  maximum: 14400,
});

const ann = (title: string, kind: "read" | "write" | "destroy", idempotent = kind === "read", openWorld = false): Annotations => ({
  title,
  readOnlyHint: kind === "read",
  destructiveHint: kind === "destroy",
  idempotentHint: idempotent,
  openWorldHint: openWorld,
});

export const MCP_TOOLS: readonly McpTool[] = [
  {
    name: "account_get",
    description: "Who this server sees the caller as: user, team and role.",
    inputSchema: obj({}),
    annotations: ann("Who am I", "read"),
    run: (ops) => ops.whoami(),
  },
  {
    name: "machine_list",
    description: "List the caller's Cloud machines with their ids, names, sizes and states.",
    inputSchema: obj({ all: bool("Also list the warm pool's spare machines. Default false.") }),
    annotations: ann("List machines", "read"),
    run: (ops, a) => ops.machineList(a),
  },
  {
    name: "machine_create",
    description: "Make a new Cloud machine. Answers its machine_id; chat_start can also make one on its own.",
    inputSchema: obj({ size: sizeProp, name: str("A name for the machine.") }),
    annotations: ann("Create machine", "write"),
    run: (ops, a) => ops.machineCreate(a),
  },
  {
    name: "machine_status",
    description: "One machine's state (creating, booting, ready, busy, pausing, paused, resuming, error) and settings.",
    inputSchema: machineOnly,
    annotations: ann("Machine status", "read"),
    run: (ops, a) => ops.machineStatus(a),
  },
  {
    name: "machine_pause",
    description: "Pause a machine, keeping its memory and disk. machine_resume, a new chat or a prompt starts it again.",
    inputSchema: machineOnly,
    annotations: ann("Pause machine", "write", true),
    run: (ops, a) => ops.machinePause(a),
  },
  {
    name: "machine_resume",
    description: "Resume a paused machine.",
    inputSchema: machineOnly,
    annotations: ann("Resume machine", "write", true),
    run: (ops, a) => ops.machineResume(a),
  },
  {
    name: "machine_delete",
    description: "Delete a machine and everything on it. This cannot be undone; snapshot it first to keep its disk.",
    inputSchema: obj({ machine: str("The machine's id or name. Required: delete never picks a machine for you.") }, ["machine"]),
    annotations: ann("Delete machine", "destroy", true),
    run: (ops, a) => ops.machineDelete(a),
  },
  {
    name: "machine_exec",
    description:
      "Run a command on a machine and answer exit_code, stdout and stderr. A paused machine is resumed first. " +
      "One element in `command` is a shell line (`ls | wc -l`); several are an argv, run without a shell.",
    inputSchema: obj(
      {
        machine,
        command: { type: "array", items: { type: "string" }, minItems: 1, description: "The shell line (one element) or the argv (several)." },
        cwd: str("The folder to run in, on the machine. Default: the machine's home."),
      },
      ["command"],
    ),
    annotations: ann("Run command", "destroy", false, true),
    run: (ops, a) => ops.machineExec(a),
  },
  {
    name: "machine_resize",
    description: "Change a machine's size, or grow its disk.",
    inputSchema: obj({ machine, size: sizeProp, disk_gib: int("The new disk size in GiB; a disk only grows.", { minimum: 1 }) }),
    annotations: ann("Resize machine", "write", true),
    run: (ops, a) => ops.machineResize(a),
  },
  {
    name: "machine_rename",
    description: "Rename a machine.",
    inputSchema: obj({ machine, name: str("The new name.") }, ["name"]),
    annotations: ann("Rename machine", "write", true),
    run: (ops, a) => ops.machineRename(a),
  },
  {
    name: "machine_keep",
    description: "Keep a machine: nothing deletes it automatically. off: true lets the plan's retention apply again.",
    inputSchema: obj({ machine, off: bool("Stop keeping it. Default false.") }),
    annotations: ann("Keep machine", "write", true),
    run: (ops, a) => ops.machineKeep(a),
  },
  {
    name: "machine_keep_warm",
    description: "Set how long a machine may sit idle before it pauses. An idle hour costs the machine's running rate.",
    inputSchema: obj({
      machine,
      idle_minutes: int("Idle minutes before it pauses. 0 means never pause early. Leave out for the server's default.", { minimum: 0 }),
    }),
    annotations: ann("Keep machine warm", "write", true),
    run: (ops, a) => ops.machineKeepWarm({ machine: a.machine, idle_ms: a.idle_minutes === undefined ? null : a.idle_minutes * 60_000 }),
  },
  {
    name: "machine_snapshot",
    description: "Snapshot a machine's disk. Answers snapshot_id, which snapshot_restore starts a new machine from.",
    inputSchema: machineOnly,
    annotations: ann("Snapshot machine", "write"),
    run: (ops, a) => ops.machineSnapshot(a),
  },
  {
    name: "machine_fork",
    description: "Copy a machine into a new one.",
    inputSchema: obj({ machine, name: str("A name for the copy.") }),
    annotations: ann("Fork machine", "write"),
    run: (ops, a) => ops.machineFork(a),
  },
  {
    name: "machine_ssh",
    description: "The host, port, user and key that `ssh` and `scp` need to reach a machine.",
    inputSchema: machineOnly,
    annotations: ann("SSH access", "write"),
    run: (ops, a) => ops.machineSsh(a),
  },
  {
    name: "snapshot_list",
    description: "List snapshots, of every machine or of one.",
    inputSchema: machineOnly,
    annotations: ann("List snapshots", "read"),
    run: (ops, a) => ops.snapshotList(a),
  },
  {
    name: "snapshot_restore",
    description: "Start a new machine from a snapshot.",
    inputSchema: obj({ snapshot: str("The snapshot_id."), name: str("A name for the new machine."), size: sizeProp }, ["snapshot"]),
    annotations: ann("Restore snapshot", "write"),
    run: (ops, a) => ops.snapshotRestore(a),
  },
  {
    name: "snapshot_delete",
    description: "Delete a snapshot. This cannot be undone.",
    inputSchema: obj({ snapshot: str("The snapshot_id.") }, ["snapshot"]),
    annotations: ann("Delete snapshot", "destroy", true),
    run: (ops, a) => ops.snapshotDelete(a),
  },
  {
    name: "chat_list",
    description: "List the caller's chats, newest first, with their thread ids, machines and statuses.",
    inputSchema: obj({ limit: int("The most chats to list. Default 50.", { minimum: 1, maximum: 1000 }) }),
    annotations: ann("List chats", "read"),
    run: (ops, a) => ops.chatList(a),
  },
  {
    name: "chat_start",
    description:
      "Start an agent chat on a Cloud machine and send it a first prompt, in one step. With no machine named, it takes a warm " +
      "spare or makes a new machine. Answers thread_id (use it with chat_send, chat_state and chat_read), session_id and stages " +
      "(where the start's time went, in ms). With wait: true it also answers state and the agent's reply.",
    inputSchema: obj({
      prompt: str("The first prompt. Without it the chat starts and nothing is sent."),
      agent: str("The harness. Default claude.", { enum: ["claude", "codex", "echo"] }),
      model: str("The model the agent starts on, for example claude-haiku-5-5. Default: the harness's own."),
      effort: str("Thinking effort.", { enum: ["low", "medium", "high", "xhigh", "max"] }),
      mode: str("The permission mode the agent starts in.", { enum: ["default", "acceptEdits", "plan", "bypassPermissions"] }),
      machine: str("Start on this existing machine (id or name). A paused one is resumed."),
      machine_name: str("Start on the machine with this name, making it when none has it."),
      size: sizeProp,
      cwd: str("A folder on the machine to start in. Default: a new folder of the chat's own."),
      repo: str("A GitHub repository, OWNER/NAME or OWNER/NAME@REF, cloned on the machine; the chat starts in the clone."),
      environment: str("The Cloud environment (its env_ id or name) a new machine boots in."),
      title: str("The chat's name."),
      wait: bool("Wait for the turn to end and answer the reply. Default false."),
      timeout_s: timeout,
    }),
    annotations: ann("Start chat", "write", false, true),
    run: (ops, a) => ops.chatStart(a),
  },
  {
    name: "chat_send",
    description: "Send the next prompt to a chat. With wait: true, answers the reply once the turn ends.",
    inputSchema: obj(
      { thread, text: str("The prompt."), wait: bool("Wait for the turn to end and answer the reply. Default false."), timeout_s: timeout },
      ["thread", "text"],
    ),
    annotations: ann("Send prompt", "write", false, true),
    run: (ops, a) => ops.chatSend(a),
  },
  {
    name: "chat_state",
    description:
      "A chat's newest turn: state is starting, ready, running, permission_waiting (with the card's request_id and options), " +
      "ended (with reply) or failed (with error). wait_s waits that long for the turn to settle.",
    inputSchema: obj({ thread, wait_s: timeout }, ["thread"]),
    annotations: ann("Chat state", "read"),
    run: (ops, a) => ops.chatState(a),
  },
  {
    name: "chat_read",
    description:
      "A chat's transcript as events in order (user, text, thinking, tool, permission, status, turn_end, error), streamed deltas merged. " +
      "Pass the answer's last_seq as `after` to read only what is new.",
    inputSchema: obj(
      { thread, after: int("Only events after this seq.", { minimum: 0 }), limit: int("Keep only the newest N events.", { minimum: 1 }) },
      ["thread"],
    ),
    annotations: ann("Read chat", "read"),
    run: (ops, a) => ops.chatRead(a),
  },
  {
    name: "chat_interrupt",
    description: "Stop a chat's running turn. The chat stays; chat_send starts the next turn.",
    inputSchema: obj({ thread }, ["thread"]),
    annotations: ann("Interrupt chat", "write", true),
    run: (ops, a) => ops.chatInterrupt(a),
  },
  {
    name: "chat_permission",
    description: "Answer a chat's permission card with one of its options (request_id and the option ids are in chat_state).",
    inputSchema: obj({ thread, request_id: str("The card's request_id."), option_id: str("The id of the option to choose.") }, [
      "thread",
      "request_id",
      "option_id",
    ]),
    annotations: ann("Answer permission", "write", false, true),
    run: (ops, a) => ops.chatPermission(a),
  },
];

/** The current Cloud's tool names, kept callable (not listed) so its prompts and scripts carry over. */
export const MCP_TOOL_ALIASES: Readonly<Record<string, string>> = {
  cloud_machines: "machine_list",
  cloud_chat_start: "chat_start",
  cloud_chat_send: "chat_send",
  cloud_chat_status: "chat_state",
  list_machines: "machine_list",
  create_machine: "machine_create",
  pause_machine: "machine_pause",
  resume_machine: "machine_resume",
  delete_machine: "machine_delete",
  get_account: "account_get",
};

const byName = new Map(MCP_TOOLS.map((t) => [t.name, t]));

function typeOk(v: unknown, s: Json): boolean {
  switch (s.type) {
    case "string":
      return typeof v === "string";
    case "integer":
      return typeof v === "number" && Number.isInteger(v);
    case "boolean":
      return typeof v === "boolean";
    case "array":
      return Array.isArray(v) && v.every((x) => typeOk(x, (s.items as Json) ?? {})) && v.length >= ((s.minItems as number) ?? 0);
    default:
      return true;
  }
}

/** Checks arguments against a tool's schema; the message names the first problem. */
export function validateArgs(schema: Schema, args: unknown): string | null {
  if (args === null || typeof args !== "object" || Array.isArray(args)) return "arguments must be an object";
  const a = args as Json;
  for (const k of schema.required ?? []) if (a[k] === undefined) return `missing required argument ${k}`;
  for (const [k, v] of Object.entries(a)) {
    const s = schema.properties[k];
    if (!s) return `unknown argument ${k}; this tool takes ${Object.keys(schema.properties).join(", ") || "none"}`;
    if (v === undefined) continue;
    if (!typeOk(v, s)) return `${k} must be ${s.type === "array" ? "an array of strings" : `a ${s.type}`}`;
    if (Array.isArray(s.enum) && !s.enum.includes(v)) return `${k} must be one of ${s.enum.join(", ")}`;
    if (typeof v === "number" && typeof s.minimum === "number" && v < s.minimum) return `${k} must be at least ${s.minimum}`;
    if (typeof v === "number" && typeof s.maximum === "number" && v > s.maximum) return `${k} must be at most ${s.maximum}`;
  }
  return null;
}

type ToolResult = { content: { type: "text"; text: string }[]; structuredContent?: Json; isError?: boolean };

const toolError = (code: string, message: string, details?: unknown): ToolResult => {
  const structured = { error: { code, message, ...(details !== undefined ? { details } : {}) } };
  return { content: [{ type: "text", text: JSON.stringify(structured) }], structuredContent: structured, isError: true };
};

export async function callTool(ops: Ops, name: string, args: unknown): Promise<ToolResult> {
  const tool = byName.get(name) ?? byName.get(MCP_TOOL_ALIASES[name] ?? "");
  if (!tool) return toolError("tool.unknown", `no tool ${name}; tools/list names them`);
  const bad = validateArgs(tool.inputSchema, args ?? {});
  if (bad) return toolError("tool.bad_arguments", `${tool.name}: ${bad}`);
  try {
    const { exit, ...structured } = (await tool.run(ops, args ?? {})) as Json;
    // A failed turn is the chat's news (state: "failed"), not the tool's: only a refused call is an error.
    void exit;
    return { content: [{ type: "text", text: JSON.stringify(structured) }], structuredContent: structured };
  } catch (e) {
    const err = toOpError(e, tool.name);
    return toolError(err.code, err.message, err.details);
  }
}

type RpcRequest = { jsonrpc?: string; id?: string | number | null; method?: string; params?: Json };
type RpcResponse = { jsonrpc: "2.0"; id: string | number | null; result?: unknown; error?: { code: number; message: string } };

const INSTRUCTIONS =
  "cmux Cloud v2 (cloud-ts): machines and the agent chats on them. Start work with chat_start (it places a machine itself), " +
  "follow it with chat_state (wait_s) or chat_send with wait, read transcripts with chat_read, and run commands with machine_exec. " +
  "A tool whose route this server lacks answers server.unavailable.";

/** One JSON-RPC message in, its response out (null for a notification). */
export async function handleMcp(ops: Ops, msg: unknown): Promise<RpcResponse | null> {
  const m = msg as RpcRequest;
  if (!m || typeof m !== "object" || typeof m.method !== "string")
    return { jsonrpc: "2.0", id: (m as RpcRequest)?.id ?? null, error: { code: -32600, message: "invalid request" } };
  if (m.id === undefined || m.id === null) return null; // a notification (notifications/initialized, cancelled, …)
  const ok = (result: unknown): RpcResponse => ({ jsonrpc: "2.0", id: m.id!, result });
  switch (m.method) {
    case "initialize": {
      const asked = String(m.params?.protocolVersion ?? "");
      const version = (MCP_PROTOCOL_VERSIONS as readonly string[]).includes(asked) ? asked : MCP_PROTOCOL_VERSIONS[0];
      return ok({
        protocolVersion: version,
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: MCP_SERVER_NAME, version: MCP_SERVER_VERSION },
        instructions: INSTRUCTIONS,
      });
    }
    case "ping":
      return ok({});
    case "tools/list":
      return ok({ tools: MCP_TOOLS.map(({ run: _run, ...t }) => t) });
    case "tools/call": {
      const name = m.params?.name;
      if (typeof name !== "string") return { jsonrpc: "2.0", id: m.id, error: { code: -32602, message: "tools/call needs params.name" } };
      return ok(await callTool(ops, name, m.params?.arguments));
    }
    case "resources/list":
      return ok({ resources: [] });
    case "prompts/list":
      return ok({ prompts: [] });
    default:
      return { jsonrpc: "2.0", id: m.id, error: { code: -32601, message: `method not found: ${m.method}` } };
  }
}

/** A JSON-RPC body (one message or a batch) in, the body to answer with out (null: nothing to say). */
export async function handleMcpBody(ops: Ops, body: unknown): Promise<RpcResponse | RpcResponse[] | null> {
  if (!Array.isArray(body)) return handleMcp(ops, body);
  if (!body.length || body.length > 16) return { jsonrpc: "2.0", id: null, error: { code: -32600, message: "a batch holds 1 to 16 requests" } };
  const out: RpcResponse[] = [];
  for (const one of body) {
    const r = await handleMcp(ops, one);
    if (r) out.push(r);
  }
  return out.length ? out : null;
}

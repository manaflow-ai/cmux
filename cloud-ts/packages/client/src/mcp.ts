import { AGENTS, type Ops, toOpError } from "./ops.ts";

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

const environment = str("The environment: its env_ id or name from environment_list.");
const repoProp = str("A repository: OWNER/NAME, OWNER/NAME@REF, or any clone URL (https, ssh, file).");
const refProp = str("The branch, tag or commit to check out. Default: the repository's default branch.");
const envVars = { type: "object", description: "Environment variables as an object of strings. Values are stored and never returned.", additionalProperties: { type: "string" } };
const team = str("The team: its team_ id or name from team_list. Default: the team the caller acts in.");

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
    name: "token_list",
    description: "List the caller's API tokens (ids, names and how each starts; never the secrets).",
    inputSchema: obj({}),
    annotations: ann("List API tokens", "read"),
    run: (ops) => ops.tokenList(),
  },
  {
    name: "token_create",
    description:
      "Mint an API token for the team the caller acts in. The secret is in the answer once. The server only lets a signed-in person do this " +
      "(a web session), not another API token.",
    inputSchema: obj({ name: str("A name to recognize the token by."), expires_in_days: int("Days until it expires. Default 90.", { minimum: 1, maximum: 3650 }) }),
    annotations: ann("Create API token", "write"),
    run: (ops, a) => ops.tokenCreate(a),
  },
  {
    name: "token_revoke",
    description: "Revoke an API token by its token_id or name. Anything using it stops working at once.",
    inputSchema: obj({ token: str("The token_id (pat_…) or the token's name.") }, ["token"]),
    annotations: ann("Revoke API token", "destroy", true),
    run: (ops, a) => ops.tokenRevoke(a),
  },
  {
    name: "team_list",
    description: "List the teams the caller can act in, with the caller's role in each.",
    inputSchema: obj({}),
    annotations: ann("List teams", "read"),
    run: (ops) => ops.teamList(),
  },
  {
    name: "team_create",
    description: "Make a team the caller administers. The server only lets a signed-in person do this (a web session), not an API token.",
    inputSchema: obj({ name: str("The team's name.") }, ["name"]),
    annotations: ann("Create team", "write"),
    run: (ops, a) => ops.teamCreate(a),
  },
  {
    name: "team_members",
    description: "List a team's members and pending invites.",
    inputSchema: obj({ team }),
    annotations: ann("List team members", "read"),
    run: (ops, a) => ops.teamMembers(a),
  },
  {
    name: "team_add_member",
    description: "Add a person to a team by user id, or by email (an email the server cannot verify yet becomes an invite). Team admins only.",
    inputSchema: obj({ team, user: str("The person's user id (user_…)."), email: str("The person's email."), role: str("Their role. Default member.", { enum: ["admin", "member"] }) }),
    annotations: ann("Add team member", "write", true),
    run: (ops, a) => ops.teamAdd(a),
  },
  {
    name: "team_remove_member",
    description: "Remove a person from a team; their API tokens for it stop working. Team admins only (anyone may remove themselves).",
    inputSchema: obj({ team, user: str("The person's user id (user_…).") }, ["user"]),
    annotations: ann("Remove team member", "destroy", true),
    run: (ops, a) => ops.teamRemove(a),
  },
  {
    name: "limits_get",
    description: "The team's machine caps (max_machines, max_running; null is no limit) and how many machines it has and runs now.",
    inputSchema: obj({}),
    annotations: ann("Machine limits", "read"),
    run: (ops) => ops.limits(),
  },
  {
    name: "spare_list",
    description: "Machines waiting to be claimed by a new chat, per size: running pool spares, and paused spares (warming, paused, wanted).",
    inputSchema: obj({}),
    annotations: ann("List spares", "read"),
    run: (ops) => ops.spares(),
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
    description: "Change a machine's size. The machine must be ready or paused, with no turn running.",
    inputSchema: obj({ machine, size: sizeProp }, ["size"]),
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
    description: "Keep a machine: it is never paused for being idle and nothing deletes it automatically. off: true ends the keep.",
    inputSchema: obj({ machine, off: bool("Stop keeping it. Default false."), for_s: int("End the keep by itself after this many seconds.", { minimum: 1 }) }),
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
    description: "Snapshot a machine's disk. Answers snapshot_id: snapshot_restore starts a new machine from it, machine_restore puts it back in a machine's place.",
    inputSchema: obj({ machine, name: str("A name for the snapshot.") }),
    annotations: ann("Snapshot machine", "write"),
    run: (ops, a) => ops.machineSnapshot(a),
  },
  {
    name: "machine_fork",
    description: "Copy a machine (its disk as it is now) into a new machine.",
    inputSchema: obj({ machine, name: str("A name for the copy."), size: sizeProp }),
    annotations: ann("Fork machine", "write"),
    run: (ops, a) => ops.machineFork(a),
  },
  {
    name: "machine_restore",
    description:
      "Put a snapshot's disk in a machine's place: same name, size and settings, on a new machine_id. The original machine is deleted " +
      "unless keep_original is true.",
    inputSchema: obj({ machine, snapshot: str("The snapshot_id or snapshot name."), keep_original: bool("Keep the original machine too. Default false.") }, ["snapshot"]),
    annotations: ann("Restore machine", "destroy"),
    run: (ops, a) => ops.machineRestore(a),
  },
  {
    name: "machine_ssh",
    description:
      "A login to a machine's sshd that expires by itself: user, host name, host key line and a private key (made for this call unless public_key is given). The machine has no inbound port: ssh reaches it through the control plane (`cloud-ts machine ssh` writes the ssh config with the ProxyCommand). Prefer machine_exec and the file tools when a command or a file is all that is needed.",
    inputSchema: obj({ machine, ttl_s: int("How long the login is valid, in seconds. Default 300.", { minimum: 1 }), public_key: str("An OpenSSH public key to authorize instead of making a new pair.") }),
    annotations: ann("SSH access", "write"),
    run: (ops, a) => ops.machineSsh(a),
  },
  {
    name: "file_list",
    description: "List a folder on a machine. Paths are absolute, or relative to the machine's home.",
    inputSchema: obj({ machine, path: str("The folder. Default: the home folder.") }),
    annotations: ann("List files", "read"),
    run: (ops, a) => ops.fileList(a),
  },
  {
    name: "file_read",
    description: "Read a file on a machine: its text (or base64 for binary), at most max_bytes of it. truncated says whether more is left; continue with offset.",
    inputSchema: obj(
      {
        machine,
        path: str("The file."),
        encoding: str("utf8 (default) or base64.", { enum: ["utf8", "base64"] }),
        max_bytes: int("Bytes to read at most. Default 262144.", { minimum: 1 }),
        offset: int("Start at this byte. Default 0.", { minimum: 0 }),
      },
      ["path"],
    ),
    annotations: ann("Read file", "read"),
    run: (ops, a) => ops.fileRead(a),
  },
  {
    name: "file_write",
    description: "Write a file on a machine (replacing it, or appending). Missing folders are made.",
    inputSchema: obj(
      {
        machine,
        path: str("The file."),
        content: str("What to write."),
        encoding: str("How content is encoded: utf8 (default) or base64.", { enum: ["utf8", "base64"] }),
        append: bool("Add to the end instead of replacing. Default false."),
      },
      ["path", "content"],
    ),
    annotations: ann("Write file", "write"),
    run: (ops, a) => ops.fileWrite(a),
  },
  {
    name: "file_delete",
    description: "Delete a file or, with recursive, a folder on a machine.",
    inputSchema: obj({ machine, path: str("The file or folder."), recursive: bool("Delete a folder and everything in it. Default false.") }, ["path"]),
    annotations: ann("Delete file", "destroy"),
    run: (ops, a) => ops.fileDelete(a),
  },
  {
    name: "terminal_list",
    description: "The terminals open on a machine. A terminal keeps running when nobody views it.",
    inputSchema: machineOnly,
    annotations: ann("List terminals", "read"),
    run: (ops, a) => ops.terminalList(a),
  },
  {
    name: "model_usage",
    description: "Model requests and tokens the machines used through the control plane's model route, in total and grouped.",
    inputSchema: obj({
      thread: str("Only this chat."),
      machine: str("Only this machine."),
      group_by: str("What to group by. Default thread.", { enum: ["thread", "user", "model", "day", "machine"] }),
    }),
    annotations: ann("Model usage", "read"),
    run: (ops, a) => ops.modelUsage(a),
  },
  {
    name: "host_list",
    description: "The caller's own computers that are connected and serve host calls, and the operations each allows.",
    inputSchema: obj({}),
    annotations: ann("List hosts", "read"),
    run: (ops) => ops.hostList(),
  },
  {
    name: "move_list",
    description: "Chats that moved between a computer and Cloud, and where each is now (local or cloud).",
    inputSchema: obj({}),
    annotations: ann("List moved chats", "read"),
    run: (ops) => ops.moveList(),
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
    description: "Start a new machine from a snapshot (machine_restore replaces an existing machine instead).",
    inputSchema: obj({ snapshot: str("The snapshot_id or snapshot name."), name: str("A name for the new machine."), size: sizeProp }, ["snapshot"]),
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
      agent: str("The harness. Default claude. harness_list names the ones a machine can run.", { enum: [...AGENTS] }),
      model: str("The model the agent starts on, for example claude-haiku-5-5. Default: the harness's own."),
      effort: str("Thinking effort: low, medium, high, xhigh, max, or another id the harness offers (harness_list)."),
      mode: str("The permission mode the agent starts in: default, acceptEdits, plan, bypassPermissions, or the harness's own mode id."),
      machine: str("Start on this existing machine (id or name). A paused one is resumed."),
      machine_name: str("Start on the machine with this name, making it when none has it."),
      size: sizeProp,
      cwd: str("A folder on the machine to start in. Default: a new folder of the chat's own."),
      repo: str("A repository, OWNER/NAME, OWNER/NAME@REF or a clone URL, cloned on the machine (or reused there); the chat starts in the checkout."),
      ref: refProp,
      environment: str("The Cloud environment (its env_ id or name): a new machine boots from its snapshot with the repo and its dependencies in place."),
      git_token: str("A git credential for this chat's clone and its session only. Never stored."),
      github_token: str("The caller's own GitHub token, carried for this chat only (kept in memory, never stored)."),
      title: str("The chat's name."),
      wait: bool("Wait for the turn to end and answer the reply. Default false."),
      timeout_s: timeout,
    }),
    annotations: ann("Start chat", "write", false, true),
    run: (ops, a) => ops.chatStart(a),
  },
  {
    name: "chat_send",
    description:
      "Send the next prompt to a chat. While a turn runs the prompt waits in the chat's queue (chat_state lists it as queued), " +
      "or with steer: true goes into the running turn. With wait: true, answers the reply once the turn ends.",
    inputSchema: obj(
      {
        thread,
        text: str("The prompt."),
        steer: bool("Put the prompt into the running turn instead of queueing it. Default false."),
        wait: bool("Wait for the turn to end and answer the reply. Default false."),
        timeout_s: timeout,
      },
      ["thread", "text"],
    ),
    annotations: ann("Send prompt", "write", false, true),
    run: (ops, a) => ops.chatSend(a),
  },
  {
    name: "chat_state",
    description:
      "A chat's newest turn: state is starting, ready, running, permission_waiting (with the card's request_id and options), " +
      "question_waiting (with the question's request_id and fields), ended (with reply) or failed (with error). Also the prompts " +
      "still queued and the harness's current model, effort and mode when it reported them. wait_s waits that long for the turn to settle.",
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
    name: "chat_cd",
    description:
      "Move a chat into a repository on its machine: the checkout is made or reused, and the chat's agent starts again in that folder " +
      "with a fresh context (the transcript continues). The chat must not be in the middle of a turn.",
    inputSchema: obj(
      {
        thread,
        repo: repoProp,
        ref: refProp,
        prompt: str("A first prompt in the new folder."),
        update: bool("Fetch and fast-forward a checkout that is already there. Default false."),
        git_token: str("A git credential for this clone and session only. Never stored."),
      },
      ["thread", "repo"],
    ),
    annotations: ann("Move chat to a repo", "write", false, true),
    run: (ops, a) => ops.chatCd(a),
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
  {
    name: "chat_answer",
    description: "Answer a question the agent asked (chat_state names its request_id and fields): accept with content, decline or cancel.",
    inputSchema: obj(
      {
        thread,
        request_id: str("The question's request_id."),
        action: str("Default accept.", { enum: ["accept", "decline", "cancel"] }),
        content: { type: "object", description: "The answers, field key to value. With accept." },
      },
      ["thread", "request_id"],
    ),
    annotations: ann("Answer question", "write", false, true),
    run: (ops, a) => ops.chatAnswer(a),
  },
  {
    name: "chat_config",
    description: "Change a chat's model, effort, permission mode or another harness setting mid-chat. harness_list names the choices.",
    inputSchema: obj(
      {
        thread,
        model: str("The model id."),
        effort: str("The effort id."),
        mode: str("default, acceptEdits, plan, bypassPermissions, or the harness's own mode id."),
        config: { type: "object", description: "Other harness settings, config id to value.", additionalProperties: { type: "string" } },
      },
      ["thread"],
    ),
    annotations: ann("Configure chat", "write", false, true),
    run: (ops, a) => ops.chatConfig(a),
  },
  {
    name: "chat_unqueue",
    description: "Drop a prompt that still waits behind a chat's running turn (prompt_id from chat_send or chat_state).",
    inputSchema: obj({ thread, prompt_id: str("The queued prompt's id.") }, ["thread", "prompt_id"]),
    annotations: ann("Drop queued prompt", "write", true, true),
    run: (ops, a) => ops.chatUnqueue(a),
  },
  {
    name: "harness_list",
    description:
      "The harnesses (claude, codex, ...) with what each offers: whether a machine can run it, its models, efforts, modes and slash " +
      "commands. A harness no machine has started yet has no options; probe starts it once on a machine and waits for them.",
    inputSchema: obj({ machine, probe: str("A harness id to start once so its options are known.") }),
    annotations: ann("List harnesses", "read"),
    run: (ops, a) => ops.harnessList(a),
  },
  {
    name: "repo_list",
    description: "The repository checkouts on a machine (folder, remote, branch, commit) and the folder each live chat runs in.",
    inputSchema: machineOnly,
    annotations: ann("List checkouts", "read"),
    run: (ops, a) => ops.repoList(a),
  },
  {
    name: "environment_list",
    description: "List the team's environments: a repo, a setup script and env vars, built once into a snapshot that new chats boot from.",
    inputSchema: obj({}),
    annotations: ann("List environments", "read"),
    run: (ops) => ops.environmentList(),
  },
  {
    name: "environment_get",
    description: "One environment: its definition, status (none, building, ready, stale, failed), snapshot and newest build.",
    inputSchema: obj({ environment }, ["environment"]),
    annotations: ann("Environment", "read"),
    run: (ops, a) => ops.environmentGet(a),
  },
  {
    name: "environment_create",
    description:
      "Define an environment and build its snapshot: a machine boots, clones the repo, runs the setup script and is snapshotted. " +
      "chat_start with `environment` then boots from that snapshot. With wait: true, answers once the build is ready or failed.",
    inputSchema: obj(
      {
        name: str("The environment's name."),
        repo: repoProp,
        ref: refProp,
        setup: str("A shell script run in the checkout to install dependencies. It stops at the first failing command."),
        env: envVars,
        git_token: str("A git credential for builds and for chats of this environment. Stored; never returned."),
        size: sizeProp,
        spares: int("Machines kept booted from the snapshot, so a new chat claims one with no boot. Default 0.", { minimum: 0, maximum: 5 }),
        fetch_on_start: bool("Fetch the repo on every chat start. Default false."),
        build: bool("Build now. Default true."),
        wait: bool("Wait for the build. Default false."),
        timeout_s: timeout,
      },
      ["name", "repo"],
    ),
    annotations: ann("Create environment", "write", false, true),
    run: (ops, a) => ops.environmentCreate(a),
  },
  {
    name: "environment_update",
    description: "Change an environment. A changed repo, ref, setup, env or size makes its snapshot stale and rebuilds it; chats keep booting from the old one meanwhile.",
    inputSchema: obj(
      {
        environment,
        name: str("A new name."),
        repo: repoProp,
        ref: refProp,
        setup: str("The setup script."),
        env: envVars,
        set_env: { ...envVars, description: "Variables to set, keeping the others (values are write-only, so prefer this to env)." },
        remove_env: { type: "array", items: { type: "string" }, description: "Variable names to remove." },
        git_token: str("A new git credential."),
        size: sizeProp,
        spares: int("Machines kept booted from the snapshot.", { minimum: 0, maximum: 5 }),
        fetch_on_start: bool("Fetch the repo on every chat start."),
        wait: bool("Wait for the rebuild, when the change starts one. Default false."),
        timeout_s: timeout,
      },
      ["environment"],
    ),
    annotations: ann("Update environment", "write", true, true),
    run: (ops, a) => ops.environmentUpdate(a),
  },
  {
    name: "environment_build",
    description: "Rebuild an environment's snapshot (answers the running build when there is one). With wait: true, answers once it is ready or failed.",
    inputSchema: obj({ environment, wait: bool("Wait for the build. Default false."), timeout_s: timeout }, ["environment"]),
    annotations: ann("Build environment", "write", false, true),
    run: (ops, a) => ops.environmentBuild(a),
  },
  {
    name: "environment_build_log",
    description: "A build's status and log (the newest build when none is named). Pass the answer's log_offset as `since` to tail a running build.",
    inputSchema: obj({ environment, build: str("The build_id. Default: the newest."), since: int("Only the log after this offset.", { minimum: 0 }) }, ["environment"]),
    annotations: ann("Environment build log", "read"),
    run: (ops, a) => ops.environmentBuildLog(a),
  },
  {
    name: "environment_delete",
    description: "Delete an environment, its snapshot and its spare machines. Chats already started from it keep running.",
    inputSchema: obj({ environment }, ["environment"]),
    annotations: ann("Delete environment", "destroy", true),
    run: (ops, a) => ops.environmentDelete(a),
  },
  {
    name: "github_status",
    description: "Whether this Cloud has a GitHub App set up, and the team's installations of it.",
    inputSchema: obj({ refresh: bool("Ask GitHub about each installation again first. Default false.") }),
    annotations: ann("GitHub status", "read", true, true),
    run: (ops, a) => ops.githubStatus(a),
  },
  {
    name: "github_connect",
    description: "Start connecting GitHub for the team: answers the url a person opens in a browser to install the GitHub App.",
    inputSchema: obj({ return_to: str("A path of the web app to land on afterwards, for example /app/integrations.") }),
    annotations: ann("Connect GitHub", "write", false, true),
    run: (ops, a) => ops.githubConnect(a),
  },
  {
    name: "github_repo_list",
    description: "The repositories the team's GitHub App installations cover.",
    inputSchema: obj({ query: str("Only repositories whose OWNER/NAME contains this."), installation: int("Only this installation_id.", { minimum: 1 }) }),
    annotations: ann("List GitHub repos", "read", true, true),
    run: (ops, a) => ops.githubRepos(a),
  },
  {
    name: "github_thread_status",
    description: "Which GitHub credential serves a chat's repo (source: app or login), and what the chat needs when none does.",
    inputSchema: obj({ thread }, ["thread"]),
    annotations: ann("GitHub status of a chat", "read", true, true),
    run: (ops, a) => ops.githubThread(a),
  },
  {
    name: "github_thread_login",
    description: "Carry the caller's own GitHub token for one chat, so git and gh on its machine act as that person. Kept in memory only; clear: true forgets it.",
    inputSchema: obj({ thread, token: str("The GitHub token to carry."), clear: bool("Forget the carried login instead. Default false.") }, ["thread"]),
    annotations: ann("Carry a GitHub login", "write", true, true),
    run: (ops, a) => (a.clear ? ops.githubThreadLogout(a) : ops.githubThreadLogin(a)),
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
    case "object":
      return v !== null && typeof v === "object" && !Array.isArray(v) && Object.values(v).every((x) => typeOk(x, (s.additionalProperties as Json) ?? {}));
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
    if (!typeOk(v, s)) return `${k} must be ${s.type === "array" ? "an array of strings" : s.type === "object" ? "an object of strings" : `a ${s.type}`}`;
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
  "chat_start takes a repo (cloned on the machine) or an environment (a prebuilt snapshot: environment_create). " +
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

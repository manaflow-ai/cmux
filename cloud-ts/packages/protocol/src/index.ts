// One wire protocol for the three parties: client (web, CLI), control plane, machine agent.
// JSON text frames over WebSocket. Plain TypeScript types; no codegen step, so a change is
// picked up by every side on the next hot reload.

export const PROTOCOL_VERSION = 1;
/** The oldest version this build still speaks. */
export const PROTOCOL_MIN_VERSION = 1;
/** Whether this build speaks a peer's `hello.version`. A range: a peer one version off keeps what both know. */
export const speaksProtocol = (version: number) => version >= PROTOCOL_MIN_VERSION && version <= PROTOCOL_VERSION;

import type {
  HarnessInfo,
  PlanEntry,
  PromptPart,
  QuestionField,
  QueuedPrompt,
  SessionOptions,
  SessionResume,
  SlashCommand,
  ToolContent,
  ToolLocation,
  ToolStatus,
  Usage,
} from "./chat.ts";
export * from "./chat.ts";

/**
 * A harness id: one entry per id in apps/machine/src/agents/registry.ts, plus the built-in
 * "echo". A machine reports which ones it can run (`HarnessInfo.available`).
 */
export type AgentKind = "echo" | "claude" | "codex" | "gemini" | "opencode" | "pi" | "cursor" | "antigravity" | "hermes" | "openclaw" | "muse";
/** Reasoning effort. A harness may offer other ids (`SessionOptions.efforts`); any of its ids is accepted. */
export type Effort = "low" | "medium" | "high" | "xhigh" | "max" | (string & {});
/**
 * Permission mode. The four named ones are the composer's; the machine maps them to the
 * harness's own mode ids (`SessionOptions.modeAliases`). A harness's own id is accepted too.
 */
export type PermissionMode = "default" | "acceptEdits" | "plan" | "bypassPermissions" | (string & {});
export type RepoRef = { owner: string; name: string; ref?: string };

/** Who a request acts as. The accounts workstream fills it in; the default is one local admin. */
export type Principal = {
  kind: "user" | "machine" | "service";
  userId: string;
  teamId: string;
  role: "admin" | "member";
  sessionId?: string;
};

/**
 * Extension envelope, on every socket in both directions. A workstream adds an area by
 * defining its bodies in packages/protocol/src/ext/<ns>.ts and handling its `ns`; the core
 * unions never change. `id` pairs a request with its reply (`type` ends in ".result").
 */
export type Ext = { op: "ext"; ns: string; type: string; id?: string; body?: unknown };
export type MachineSize = "sm" | "md" | "lg" | "xl" | "2xl";
export type MachineState = "creating" | "booting" | "ready" | "busy" | "pausing" | "paused" | "resuming" | "deleted" | "error";

export const SIZES: Record<MachineSize, { vcpu: number; memGiB: number; diskGiB: number }> = {
  sm: { vcpu: 2, memGiB: 4, diskGiB: 20 },
  md: { vcpu: 4, memGiB: 8, diskGiB: 32 },
  lg: { vcpu: 8, memGiB: 16, diskGiB: 64 },
  xl: { vcpu: 16, memGiB: 32, diskGiB: 128 },
  "2xl": { vcpu: 32, memGiB: 64, diskGiB: 256 },
};

/**
 * A chat event, as stored in a thread's append-only log and streamed to clients.
 *
 * Agent events are mapped from ACP `session/update` and the adapter's requests. Nothing an
 * adapter sends is dropped: what a mapped event has no field for rides in its `raw` (the
 * update's leftover keys, such as `_meta`), and an update with no mapping arrives whole as
 * `{ t: "raw" }`. `parent` is the tool call id of the subagent run an event belongs to.
 */
export type ChatEvent =
  | { t: "user"; text: string; id?: string; content?: PromptPart[]; steer?: boolean }
  | { t: "text"; text: string; parent?: string; messageId?: string; raw?: unknown } // assistant text delta
  | { t: "thinking"; text: string; parent?: string; messageId?: string; raw?: unknown }
  | {
      // The full current state of one tool call: a later event with the same id replaces it.
      t: "tool";
      id: string;
      title: string;
      status: ToolStatus;
      detail?: string;
      kind?: string; // read, edit, execute, search, fetch, think, …
      name?: string; // the harness's tool name, e.g. "Bash"
      content?: ToolContent[];
      locations?: ToolLocation[];
      input?: unknown;
      output?: unknown;
      exit?: { code: number | null; signal?: string | null };
      parent?: string;
      raw?: unknown;
    }
  | { t: "tool_output"; id: string; terminalId?: string; data: string } // terminal output delta of a tool call
  | { t: "plan"; entries: PlanEntry[]; parent?: string; raw?: unknown } // the whole plan / todo list, replacing the last
  | {
      t: "permission";
      id: string;
      title: string;
      options: { id: string; label: string; kind?: string }[]; // kind: allow_once, allow_always, reject_once, reject_always
      toolCallId?: string;
      tool?: { kind?: string; content?: ToolContent[]; locations?: ToolLocation[]; input?: unknown };
      raw?: unknown;
    }
  | { t: "question"; id: string; message: string; fields: QuestionField[]; toolCallId?: string; url?: string; raw?: unknown } // ask-user
  | { t: "resolved"; id: string; kind: "permission" | "question"; outcome: string; content?: unknown } // a card was answered or cancelled
  | { t: "commands"; commands: SlashCommand[] } // the slash commands list, replacing the last
  // Only the terminal answer to a setting change carries its request id. Resume and picker notifications do not.
  | { t: "config"; options: SessionOptions; configMid?: string }
  | { t: "usage"; usage: Usage; raw?: unknown }
  | { t: "info"; title?: string; raw?: unknown } // session info, e.g. the harness's title
  | { t: "queue"; items: QueuedPrompt[] } // prompts waiting behind the running turn, replacing the last
  | { t: "resumed"; how: "resume" | "load" | "new"; reason: string } // the agent was restarted; "new" lost its context
  | { t: "raw"; kind: string; data: unknown } // an ACP update or notification with no mapping
  // While "starting", `detail` names the stage the start is in (a StartStage); on "error", the reason.
  | { t: "status"; status: "starting" | "ready" | "working" | "idle" | "error"; detail?: string }
  | { t: "turn_start"; id?: string } // the prompt with this id (a `user` event's) reached the agent
  | { t: "turn_end"; id?: string; stop: string } // the same prompt ID, even if replay lost its start. Older machines omit it.
  // `code` and `details`: a refusal a client acts on (ext/plan.ts `Refusal`), e.g. a plan gate; absent on a plain failure.
  | { t: "error"; message: string; code?: string; details?: Record<string, unknown>; configMid?: string };

export type StoredEvent = { seq: number; ts: number; ev: ChatEvent };

/** Start-path marks, ms since the control plane received the request. */
export type StartMarks = Partial<
  Record<"received" | "machine_claimed" | "machine_ready" | "session_sent" | "session_ready" | "prompt_sent" | "first_text" | "turn_end", number>
> & { path?: "pool" | "warm" | "resume" | "cold" };

/**
 * What a person did in a chat reaches the machine once, also when its link is lost in that moment: the control plane
 * names each such message (`mid`), the agent says it has it (`session.got`) and takes a name once, and what was not
 * heard of goes again on the machine's next link. Only for an agent that says so in its hello (`takesOnce`).
 */
export type Named = { mid?: string };

/**
 * What a person types into a terminal, exactly once. A connection that dies loses what was on it, and nothing said so.
 * So a viewer names itself (`w`, a random id), numbers what it types by its place in all it ever typed there, and keeps
 * it until the machine has confirmed it (`term.typed`); the machine types only what comes next and passes over what it
 * has. Both ends must know this: an agent says so in its hello (`typesOnce`) and answers `TypedFrom`. With either one
 * older, nothing is numbered, confirmed or sent again, and all is as it was before this.
 */
/**
 * With an open: what the viewer types next is at `from`. `known`: this terminal has met it before, so one that has not (a
 * new shell) must not type for it, and answers null. `instead`: the name it had before; what still arrives under that
 * one is given up and not typed any more. `also`: names before that one, whose end this terminal has not confirmed either.
 */
export type TypedFrom = { w: string; from: number; known?: boolean; instead?: string; also?: string[] };
/** With input: its place, how long ago it was typed (ms, by the viewer's own clock), and whether it was sent before. */
export type TypedAt = { w: string; at: number; age: number; again?: boolean };
/** Numbered input older than this is not typed any more: a command somebody gave up on must not run all of a sudden. */
export const TYPED_MS = 60_000;

// ---- control plane -> machine agent ----
export type ToMachine =
  | {
      op: "session.start";
      sessionId: string;
      agent: AgentKind;
      model?: string;
      effort?: Effort;
      mode?: PermissionMode;
      cwd?: string;
      prompt?: string;
      env?: Record<string, string>;
      content?: PromptPart[]; // the first prompt's parts (images, files); `prompt` is its text
      promptId?: string;
      config?: Record<string, string>; // other harness settings by config id (e.g. fast mode)
      resume?: SessionResume; // load this harness session instead of creating one
    }
  | ({
      op: "session.prompt";
      sessionId: string;
      text: string;
      content?: PromptPart[];
      promptId?: string;
      retryEpoch?: string; // a retry only while this process can still tell whether it took mid
      steer?: boolean; // inject into the running turn instead of queueing behind it
      resume?: SessionResume; // lets a machine that lost the session load it first
    } & Named)
  // `drop`: prompts (by `mid`) sent before this and not heard of: one that still arrives is not started.
  | ({ op: "session.cancel"; sessionId: string; drop?: string[] } & Named)
  | ({ op: "session.permission"; sessionId: string; requestId: string; optionId: string } & Named)
  | ({
      op: "session.config"; // change pickers mid-thread
      sessionId: string;
      model?: string;
      effort?: Effort;
      mode?: PermissionMode;
      config?: Record<string, string>;
      resume?: SessionResume;
    } & Named)
  | ({ op: "session.answer"; sessionId: string; requestId: string; action: "accept" | "decline" | "cancel"; content?: Record<string, unknown> } & Named)
  | ({ op: "session.unqueue"; sessionId: string; promptId: string } & Named)
  | { op: "harness.probe"; agent: AgentKind } // start one, so its models and modes are known
  // `sessionId`: the chat the terminal belongs to. It opens where that chat's agent works (the session's own
  // folder on this machine), else in `cwd`, else at home: a chat's terminal and its agent are in one place.
  // `as`: this ask's own name. The shell's exit gives the last one back.
  | { op: "term.open"; termId: string; cols: number; rows: number; cwd?: string; cmd?: string[]; sessionId?: string; typed?: TypedFrom; as?: string }
  | { op: "term.input"; termId: string; data: string; typed?: TypedAt }
  | { op: "term.resize"; termId: string; cols: number; rows: number }
  | { op: "term.close"; termId: string }
  | { op: "exec"; reqId: string; cmd: string[]; cwd?: string; timeoutMs?: number }
  | { op: "ping"; at: number }
  /**
   * After a hello: the last numbered session message the control plane has from this machine. `terms`: how far it has the
   * output of each terminal somebody holds here (`TermSeq`); the agent sends what comes after that again. Always there,
   * if empty, from a control plane that passes over output it has.
   */
  | { op: "link.seq"; seq: LinkSeq | null; terms?: Record<string, TermSeq> }
  | Ext;

/**
 * A session message's place in what one agent process has sent: [process, count]. A link that
 * dies loses what was in flight. So after a hello the control plane says the last one it has,
 * the agent sends the later ones it still keeps again, and the control plane drops any it
 * already has.
 */
export type LinkSeq = [epoch: string, n: number];

/** A place in what one shell has printed: [the shell, bytes]. For the same reason as `LinkSeq`. No shell: none was heard. */
export type TermSeq = [shell: string, at: number];

// ---- machine agent -> control plane ----
export type FromMachine =
  // `build`: the SHA-256 of the agent's own file, by which a host knows one it is about to replace.
  // `makesRoom`: it ends by itself, when nothing is under way, for a next agent its host lays beside it.
  // `nextWaitsMs`: how long one has lain there. `refused`: the build the machine went back from, because it did not link.
  // `takesOnce`: this agent takes a named message once and says that it has it (`Named`). `typesOnce`: it types what a
  // viewer numbered once, and confirms it (`TypedFrom`).
  // `epoch`: this process's LinkSeq epoch. Its named-message memory ends with the process.
  | { op: "hello"; machineId: string; epoch?: string; version: number; warm: Partial<Record<AgentKind, number>>; bootMs?: number; harnesses?: HarnessInfo[]; takesOnce?: boolean; typesOnce?: boolean; confirmsConfig?: boolean; build?: string; makesRoom?: boolean; nextWaitsMs?: number; refused?: string }
  | { op: "session.got"; mid: string }
  | { op: "warm"; warm: Partial<Record<AgentKind, number>>; harnesses?: HarnessInfo[] }
  // `cwd`: the folder the session works in on the machine (a chat with no folder gets one of its own).
  | { op: "session.ready"; sessionId: string; warmHit: boolean; ms: number; acpSessionId?: string; cwd?: string; options?: SessionOptions; resumed?: boolean; seq?: LinkSeq }
  | { op: "session.event"; sessionId: string; ev: ChatEvent; seq?: LinkSeq }
  // `seq`: where `data` begins in what its shell printed. `again`: sent again unasked, on a link whose `link.seq` has not
  // come; only for a control plane that knows how far it has this terminal.
  | { op: "term.data"; termId: string; data: string; seq?: TermSeq; again?: true }
  // `as`: the ask it answers. A termId can be closed and asked for again before its first shell is gone.
  | { op: "term.exit"; termId: string; code: number | null; as?: string }
  // What viewer `w` typed is in the terminal up to `at`. Null: this terminal has not met it (its shell is a new one).
  | { op: "term.typed"; termId: string; w: string; at: number | null }
  // The terminals still running a while after a link came up: the control plane closes those nobody holds.
  | { op: "term.have"; termIds: string[] }
  | { op: "exec.result"; reqId: string; code: number | null; stdout: string; stderr: string }
  | { op: "pong"; at: number }
  | Ext;

// ---- client <-> control plane (WS /v1/live) ----
export type ToControl =
  | { op: "sub"; threadId: string; since?: number }
  | { op: "unsub"; threadId: string }
  | { op: "prompt"; threadId: string; text: string; content?: PromptPart[]; steer?: boolean }
  | { op: "cancel"; threadId: string }
  | { op: "permission"; threadId: string; requestId: string; optionId: string }
  | { op: "config"; threadId: string; model?: string; inferenceMode?: InferenceMode; effort?: Effort; mode?: PermissionMode; config?: Record<string, string> }
  | { op: "answer"; threadId: string; requestId: string; action: "accept" | "decline" | "cancel"; content?: Record<string, unknown> }
  | { op: "unqueue"; threadId: string; promptId: string }
  // `threadId`: the chat whose terminal this is; it opens in the chat's folder on the machine, not at home.
  // `has`: how far its client has the shell's output; what it lacks is sent again. No shell yet: it only says that it counts.
  // `wake: false`: its client is back after a lost connection and nobody typed. A machine asleep is not woken for it: it
  // is asked for the terminal when it links next.
  | { op: "term.open"; machineId: string; termId: string; cols: number; rows: number; threadId?: string; typed?: TypedFrom; wake?: false; has?: TermSeq }
  // `wake: false`: a program's own keys (the redraw after a new size), not a person's. With `typed`: sent again, and nobody
  // is typing it now. A machine asleep is not woken for it, and its viewer sends it once more later.
  | { op: "term.input"; termId: string; data: string; typed?: TypedAt; wake?: false }
  // `wake: false`: a window that changed size is nobody typing. A machine asleep is not woken for it, and has it when it links next.
  | { op: "term.resize"; termId: string; cols: number; rows: number; wake?: false }
  | { op: "term.close"; termId: string }
  | Ext;

export type FromControl =
  | { op: "snapshot"; threadId: string; events: StoredEvent[]; thread: ThreadInfo }
  | { op: "event"; threadId: string; e: StoredEvent }
  | { op: "thread"; thread: ThreadInfo }
  | { op: "machine"; machine: MachineInfo }
  // `seq`: where `data` begins, for a client that counts (`has`). Empty: that is all there is to send again. Beyond what
  // the client has: what lies between is gone, and it draws its screen anew.
  | { op: "term.data"; termId: string; data: string; seq?: TermSeq }
  | { op: "term.exit"; termId: string; code: number | null }
  // What viewer `w` typed is in the terminal up to `at`. Null: this terminal has not met it (its shell is a new one).
  // `repeats`: this control plane takes what is sent again with `wake: false` as the numbered input it is. One that does
  // not say so drops the number on the way, and the machine would type it a second time.
  | { op: "term.typed"; termId: string; w: string; at: number | null; repeats?: true }
  | { op: "error"; message: string }
  | Ext;

export type MachineInfo = {
  id: string;
  name: string;
  size: MachineSize;
  state: MachineState;
  driver: string;
  createdAt: number;
  lastActiveAt: number;
  pooled: boolean;
  teamId?: string | null;
  keep?: boolean; // never idle-paused
  ttlAt?: number | null; // deleted after this time
  idlePauseMs?: number | null; // per-machine override
  environmentId?: string | null;
};

/** Where a thread's start is: getting a machine, cloning its repo, bringing the person's folder, or starting the harness. */
export type StartStage = "machine" | "clone" | "folder" | "harness";

/** A chat's inference restriction, including the context it carries into a fork. */
export type InferenceMode = "free" | "free_zdr" | "zdr";
export const isInferenceMode = (mode: unknown): mode is InferenceMode => mode === "free" || mode === "free_zdr" || mode === "zdr";
// A missing field on an older client keeps the prior choice. History with no recorded
// choice can contain ZDR turns, so only a fresh chat may opt into sharing it.
export const changesInferenceMode = (prior?: InferenceMode, selected?: InferenceMode) =>
  selected !== undefined && prior !== selected && (prior !== undefined || selected === "free");
export const NEW_INFERENCE_CHAT = "Start a new chat to change the inference mode.";
export type ThreadInfo = {
  id: string;
  title: string;
  machineId: string | null;
  sessionId: string;
  agent: AgentKind;
  model: string | null;
  /** Bound to the model selection, kept on resume and never passed to the machine. */
  inferenceMode?: InferenceMode;
  /** The previous choice stays on resume. Model calls wait for the machine to answer this exact request. */
  pendingInference?: { mid: string; at: number; model: string; inferenceMode: InferenceMode };
  createdAt: number;
  lastSeq: number;
  status: "starting" | "ready" | "working" | "idle" | "error";
  marks: StartMarks;
  teamId?: string | null;
  createdBy?: string | null;
  projectId?: string | null;
  effort?: Effort | null;
  /** The environment applied at the start (the hosted backend names it; id and name only, never its values). */
  environment?: { id: string; name: string } | null;
  mode?: PermissionMode | null;
  repo?: RepoRef | null;
  cwd?: string | null;
  /** True when `cwd` is the folder the machine made for this chat alone (a chat started with no folder): where its
   * terminal opens, but no folder to offer another chat. */
  cwdOwn?: boolean | null;
  /** The creating client's own name for this thread (see CreateThreadRequest.clientRef). */
  clientRef?: string | null;
  /** The pickers as the harness last reported them. For pinned chats, `model` above is the last confirmed selection. */
  options?: SessionOptions | null;
  usage?: Usage | null;
  acpSessionId?: string | null; // the harness's own session id, for session/load
  config?: Record<string, string> | null; // other harness settings asked for, by config id
};

// ---- HTTP ----
export type CreateThreadRequest = {
  prompt?: string;
  agent?: AgentKind;
  model?: string;
  inferenceMode?: InferenceMode;
  /** When a fork carries previous messages, enforce its source thread's retention restriction again at creation. */
  forkSourceThreadId?: string;
  machineId?: string; // reuse a machine (warm path)
  size?: MachineSize;
  usePool?: boolean; // default true
  title?: string;
  effort?: Effort;
  mode?: PermissionMode;
  cwd?: string; // a folder on the machine
  repo?: RepoRef; // clone and start there (environments/repos workstream)
  /** A folder of the person's computer to start in; its manifest arrives by `POST /v1/folders/:id` (ext/folder.ts). */
  folder?: { id: string; name: string; projected?: boolean };
  environmentId?: string; // boot from this environment's snapshot
  projectId?: string;
  /**
   * The client's own id for the chat this thread is (at most 200 characters). Kept on the
   * thread; `GET /v1/threads?clientRef=...` finds it again, e.g. from another computer.
   */
  clientRef?: string;
  content?: PromptPart[]; // images and files of the first prompt
  config?: Record<string, string>; // other harness settings by config id
  /**
   * Variables for the session's environment (the composer's Cloud variables). Names are
   * letters, digits and `_`; a feature's own variable of the same name wins. Not kept on the thread.
   */
  env?: Record<string, string>;
  /**
   * What the agent is told in front of the first prompt and the person is not shown (at most 200,000
   * characters): the conversation a fork continues. Not kept on the thread; its log holds the prompt alone.
   */
  context?: string;
};
export type CreateThreadResponse = { thread: ThreadInfo };

export function parse<T>(raw: string | Buffer | ArrayBuffer | Uint8Array): T {
  const s = typeof raw === "string" ? raw : new TextDecoder().decode(raw as ArrayBuffer);
  return JSON.parse(s) as T;
}

export function newId(prefix: string): string {
  const bytes = crypto.getRandomValues(new Uint8Array(10));
  return `${prefix}_${Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("")}`;
}

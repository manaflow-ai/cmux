// One wire protocol for the three parties: client (web, CLI), control plane, machine agent.
// JSON text frames over WebSocket. Plain TypeScript types; no codegen step, so a change is
// picked up by every side on the next hot reload.

export const PROTOCOL_VERSION = 1;

export type AgentKind = "echo" | "claude" | "codex";
export type Effort = "low" | "medium" | "high" | "xhigh" | "max";
export type PermissionMode = "default" | "acceptEdits" | "plan" | "bypassPermissions";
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

/** A chat event, as stored in a thread's append-only log and streamed to clients. */
export type ChatEvent =
  | { t: "user"; text: string }
  | { t: "text"; text: string } // assistant text delta
  | { t: "thinking"; text: string }
  | { t: "tool"; id: string; title: string; status: "pending" | "running" | "done" | "failed"; detail?: string }
  | { t: "permission"; id: string; title: string; options: { id: string; label: string }[] }
  // While "starting", `detail` names the stage the start is in (a StartStage); on "error", the reason.
  | { t: "status"; status: "starting" | "ready" | "working" | "idle" | "error"; detail?: string }
  | { t: "turn_end"; stop: string }
  | { t: "error"; message: string };

export type StoredEvent = { seq: number; ts: number; ev: ChatEvent };

/** Start-path marks, ms since the control plane received the request. */
export type StartMarks = Partial<
  Record<"received" | "machine_claimed" | "machine_ready" | "session_sent" | "session_ready" | "prompt_sent" | "first_text" | "turn_end", number>
> & { path?: "pool" | "warm" | "resume" | "cold" };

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
    }
  | { op: "session.prompt"; sessionId: string; text: string }
  | { op: "session.cancel"; sessionId: string }
  | { op: "session.permission"; sessionId: string; requestId: string; optionId: string }
  | { op: "term.open"; termId: string; cols: number; rows: number; cwd?: string; cmd?: string[] }
  | { op: "term.input"; termId: string; data: string }
  | { op: "term.resize"; termId: string; cols: number; rows: number }
  | { op: "term.close"; termId: string }
  | { op: "exec"; reqId: string; cmd: string[]; cwd?: string; timeoutMs?: number }
  | { op: "ping"; at: number }
  | Ext;

// ---- machine agent -> control plane ----
export type FromMachine =
  | { op: "hello"; machineId: string; version: number; warm: Partial<Record<AgentKind, number>>; bootMs?: number }
  | { op: "warm"; warm: Partial<Record<AgentKind, number>> }
  | { op: "session.ready"; sessionId: string; warmHit: boolean; ms: number }
  | { op: "session.event"; sessionId: string; ev: ChatEvent }
  | { op: "term.data"; termId: string; data: string }
  | { op: "term.exit"; termId: string; code: number | null }
  | { op: "exec.result"; reqId: string; code: number | null; stdout: string; stderr: string }
  | { op: "pong"; at: number }
  | Ext;

// ---- client <-> control plane (WS /v1/live) ----
export type ToControl =
  | { op: "sub"; threadId: string; since?: number }
  | { op: "unsub"; threadId: string }
  | { op: "prompt"; threadId: string; text: string }
  | { op: "cancel"; threadId: string }
  | { op: "permission"; threadId: string; requestId: string; optionId: string }
  | { op: "term.open"; machineId: string; termId: string; cols: number; rows: number }
  | { op: "term.input"; termId: string; data: string }
  | { op: "term.resize"; termId: string; cols: number; rows: number }
  | { op: "term.close"; termId: string }
  | Ext;

export type FromControl =
  | { op: "snapshot"; threadId: string; events: StoredEvent[]; thread: ThreadInfo }
  | { op: "event"; threadId: string; e: StoredEvent }
  | { op: "thread"; thread: ThreadInfo }
  | { op: "machine"; machine: MachineInfo }
  | { op: "term.data"; termId: string; data: string }
  | { op: "term.exit"; termId: string; code: number | null }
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

/** Where a thread's start is: getting a machine, cloning its repo, or starting the harness. */
export type StartStage = "machine" | "clone" | "harness";

export type ThreadInfo = {
  id: string;
  title: string;
  machineId: string | null;
  sessionId: string;
  agent: AgentKind;
  model: string | null;
  createdAt: number;
  lastSeq: number;
  status: "starting" | "ready" | "working" | "idle" | "error";
  marks: StartMarks;
  teamId?: string | null;
  createdBy?: string | null;
  projectId?: string | null;
  effort?: Effort | null;
  mode?: PermissionMode | null;
  repo?: RepoRef | null;
  cwd?: string | null;
  /** The creating client's own name for this thread (see CreateThreadRequest.clientRef). */
  clientRef?: string | null;
};

// ---- HTTP ----
export type CreateThreadRequest = {
  prompt?: string;
  agent?: AgentKind;
  model?: string;
  machineId?: string; // reuse a machine (warm path)
  size?: MachineSize;
  usePool?: boolean; // default true
  title?: string;
  effort?: Effort;
  mode?: PermissionMode;
  cwd?: string; // a folder on the machine
  repo?: RepoRef; // clone and start there (environments/repos workstream)
  environmentId?: string; // boot from this environment's snapshot
  projectId?: string;
  /**
   * The client's own id for the chat this thread is (at most 200 characters). Kept on the
   * thread; `GET /v1/threads?clientRef=...` finds it again, e.g. from another computer.
   */
  clientRef?: string;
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

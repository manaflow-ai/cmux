// Host calls: an agent on a Cloud machine calls an operation on the person's own computer.
//
//   harness -> MCP entry / unix socket on the machine -> machine agent -> control plane
//     -> the thread owner's client that registered as a host -> result back the same way.
//
// The machine is untrusted: whatever it names is a claim. The host decides what is callable
// (an explicit allowlist, empty by default); the control plane only carries calls for threads
// that run on the calling machine, to hosts of that thread's owner.

export const HOST_NS = "host";

export const HOST_DEFAULT_TIMEOUT_MS = 15_000;
export const HOST_MAX_TIMEOUT_MS = 10 * 60_000;
export const HOST_MAX_PARAMS_BYTES = 16 * 1024;
export const HOST_MAX_PENDING_PER_MACHINE = 64;
export const HOST_MAX_MESSAGE_CHARS = 1024;
export const HOST_OPERATION_RE = /^[a-z][a-z0-9_.]{0,63}$/;

/** Param names that carry a command to run. Refused on every operation, at any depth. */
export const HOST_COMMAND_PARAMS = ["initial_command", "command", "tmux_start_command", "pane_start_command"] as const;

export type HostErrorCode =
  | "host.offline" // no host of the thread's owner is connected (or it went away mid-call)
  | "host.denied" // the operation is not on the host's allowlist
  | "host.bad_params" // a field the operation does not take, or a command-bearing one
  | "host.other_object" // an id param that names something other than the caller's own place
  | "host.bad_request" // malformed call (operation name, params size)
  | "host.unknown_session" // the call names no session of this machine
  | "host.limit" // too many calls waiting
  | "host.timeout"
  | "host.cancelled"
  | "host.failed"; // the operation itself threw

export type HostError = { code: HostErrorCode; message: string };

/** One operation a host offers, as shown to the agent. */
export type HostOperationInfo = { name: string; description?: string; params?: string[] };

export type HostInfo = { hostId: string; name: string; operations: HostOperationInfo[]; since: number };

// ---- client (host) <-> control plane, Ext ns "host" ----
/** type "register" (request, id set): answer `register.result` { ok, hostId }. Re-send to refresh. */
export type HostRegister = { hostId: string; name?: string; operations: HostOperationInfo[] };
export type HostRegisterResult = { ok: true; hostId: string } | { error: string };
/** type "unregister" { hostId }. A closed socket unregisters too. */
export type HostUnregister = { hostId: string };
/** control -> host, type "call". */
export type HostCall = { callId: string; threadId: string; machineId: string; operation: string; params: Record<string, unknown>; timeoutMs: number };
/** host -> control: type "chunk" (zero or more), then exactly one "result" or "error". */
export type HostChunk = { callId: string; data: unknown };
export type HostResult = { callId: string; result: unknown };
export type HostFailure = { callId: string; error: HostError };
/** control -> host, type "cancel": the caller gave up or the deadline passed. */
export type HostCancel = { callId: string; reason: "cancelled" | "timeout" };

// ---- machine <-> control plane, Ext ns "host" ----
/** machine -> control, type "call". `callId` is unique on the machine. */
export type MachineHostCall = { callId: string; sessionId: string; operation: string; params: Record<string, unknown>; timeoutMs?: number };
/** machine -> control, type "cancel". */
export type MachineHostCancel = { callId: string };
/** machine -> control, type "list" (request, id set): the operations callable for a session. */
export type MachineHostList = { sessionId: string };
export type MachineHostListResult = { online: boolean; operations: HostOperationInfo[] };
// control -> machine: type "chunk" HostChunk, "result" HostResult, "error" HostFailure.

// ---- the machine's local endpoint (unix socket, one JSON object per line) ----
/**
 * Request lines. `session` names the session; without it `cwd` (the caller's folder) picks the
 * session that runs there. Answers carry the same `id`.
 */
export type HostSocketRequest =
  | { id: string; op: "call"; session?: string; cwd?: string; operation: string; params?: Record<string, unknown>; timeoutMs?: number }
  | { id: string; op: "cancel" }
  | { id: string; op: "list"; session?: string; cwd?: string };
export type HostSocketReply =
  | { id: string; type: "chunk"; data: unknown }
  | { id: string; type: "result"; result: unknown }
  | { id: string; type: "error"; error: HostError };

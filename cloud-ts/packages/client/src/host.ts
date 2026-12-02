import type { FromControl } from "@cloud-ts/protocol";
import type { HostCall, HostCancel, HostChunk, HostError, HostErrorCode, HostFailure, HostOperationInfo, HostRegister, HostRegisterResult, HostResult } from "../../protocol/src/ext/host.ts";
import { HOST_COMMAND_PARAMS, HOST_MAX_MESSAGE_CHARS, HOST_NS, HOST_OPERATION_RE } from "../../protocol/src/ext/host.ts";
import type { CloudClient, LiveSocket } from "./index.ts";

// Serve host calls: let agents in the person's Cloud chats call chosen operations on this
// computer. Runtime-neutral (it only needs the live socket).
//
//   const host = serveHost(client, {
//     operations: {
//       "notification.create": { params: ["title", "body"], handler: (p, call) => notify(call.threadId, p.title, p.body) },
//     },
//   });
//
// A Cloud machine is an untrusted caller, so the rules are strict and not configurable:
//
// 1. Default deny. Only the operations given here can be called; with none given, nothing can.
// 2. An operation takes only the fields it lists in `params`. Any other field refuses the call.
// 3. Fields that carry a command to run (`command`, `initial_command`, `tmux_start_command`,
//    `pane_start_command`) refuse the call on every operation, at any depth, listed or not.
// 4. A field that names an object (`workspace`, `tab`, `pane`, `surface`, `window`, `session`,
//    `thread`, `machine`, or anything ending in `_id`/`_ids`) must be "current" or "caller":
//    a call acts on the calling chat's own place. The handler gets the thread id and resolves it.
// 5. Text has no control characters and is at most 4096 characters long.
//
// Before adding an operation, answer for it: can it run a command or open content here, can it
// change or close something the chat does not own, does it show local state the chat has no
// business seeing? If any answer is yes, do not add it; reshape it until every answer is no.

export type HostCallContext = {
  callId: string;
  /** The Cloud thread the calling agent runs in. "current" ids mean this thread's place. */
  threadId: string;
  machineId: string;
  operation: string;
  /** Aborted when the caller cancels or the deadline passes. */
  signal: AbortSignal;
  /** Send a partial result; the caller sees it at once. */
  emit(data: unknown): void;
};

export type HostOperation = {
  description?: string;
  /** The fields this operation takes; any other field refuses the call. Default: none. */
  params?: string[];
  handler(params: Record<string, unknown>, call: HostCallContext): unknown | Promise<unknown>;
};

export type HostOptions = {
  /** Names this computer; stable across reconnects. */
  hostId?: string;
  name?: string;
  /** The allowlist. Empty or missing: every call is refused. */
  operations?: Record<string, HostOperation>;
  /** The registration is re-sent this often, so a reconnected socket serves again. */
  refreshMs?: number;
  /** Every call and how it ended, for a log or a UI. */
  onCall?(e: { call: HostCall; status: "ok" | HostErrorCode; message?: string; ms: number }): void;
  /** Other messages on the socket this helper opened. */
  onMessage?(m: FromControl): void;
};

export type HostHandle = {
  hostId: string;
  /** Resolves once the control plane accepted the registration. */
  ready: Promise<void>;
  socket: LiveSocket;
  /** Replace the allowlist (takes effect at once here, and at the control plane on the next refresh). */
  setOperations(ops: Record<string, HostOperation>): void;
  stop(): void;
};

/** Thrown by a handler to refuse a call with a specific code. */
export class HostCallError extends Error {
  constructor(
    readonly code: HostErrorCode,
    message: string,
  ) {
    super(message);
  }
}

const OBJECT_FIELDS = new Set(["workspace", "tab", "pane", "surface", "window", "session", "thread", "machine"]);
const isIdField = (k: string) => OBJECT_FIELDS.has(k) || /(^|_)ids?$/.test(k);
const OWN = new Set(["current", "caller"]);
const COMMAND = new Set<string>(HOST_COMMAND_PARAMS);
// biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are what this refuses
const CONTROL = /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/;

function scan(v: unknown, depth = 0): HostError | null {
  if (depth > 16) return { code: "host.bad_params", message: "params are nested too deeply" };
  if (typeof v === "string") {
    if (v.length > 4096) return { code: "host.bad_params", message: "a text field is longer than 4096 characters" };
    return CONTROL.test(v) ? { code: "host.bad_params", message: "a text field has control characters" } : null;
  }
  if (Array.isArray(v)) {
    for (const x of v) {
      const e = scan(x, depth + 1);
      if (e) return e;
    }
    return null;
  }
  if (v && typeof v === "object") {
    for (const [k, x] of Object.entries(v)) {
      if (COMMAND.has(k)) return { code: "host.bad_params", message: `${k} carries a command; a Cloud chat may not send one` };
      if (isIdField(k)) {
        const ids = Array.isArray(x) ? x : [x];
        if (!ids.every((i) => typeof i === "string" && OWN.has(i)))
          return { code: "host.other_object", message: `${k} must be "current": a Cloud chat acts only on its own place` };
        continue;
      }
      const e = scan(x, depth + 1);
      if (e) return e;
    }
  }
  return null;
}

/** The policy check, on its own: null when the call may run. */
export function authorizeHostCall(operations: Record<string, HostOperation>, operation: string, params: unknown): HostError | null {
  if (typeof operation !== "string" || !HOST_OPERATION_RE.test(operation) || !Object.hasOwn(operations, operation))
    return { code: "host.denied", message: `${String(operation).slice(0, 64)} is not an operation this computer allows from Cloud` };
  if (!params || typeof params !== "object" || Array.isArray(params)) return { code: "host.bad_params", message: "params must be an object" };
  const bad = scan(params);
  if (bad) return bad;
  const allowed = new Set(operations[operation]!.params ?? []);
  const extra = Object.keys(params).find((k) => !allowed.has(k));
  return extra ? { code: "host.bad_params", message: `${operation} takes no field ${extra.slice(0, 64)}` } : null;
}

/** Register this client as a host and serve calls until `stop()`. */
export function serveHost(client: CloudClient, o: HostOptions = {}): HostHandle {
  let operations: Record<string, HostOperation> = o.operations ?? {};
  const hostId = o.hostId ?? `host_${Math.random().toString(36).slice(2, 12)}`;
  const running = new Map<string, AbortController>();
  let stopped = false;

  const socket: LiveSocket = client.live((m) => {
    if (m.op !== "ext" || m.ns !== HOST_NS) return o.onMessage?.(m);
    if (m.type === "call") void serve(m.body as HostCall);
    else if (m.type === "cancel") running.get((m.body as HostCancel).callId)?.abort();
  });
  const send = (type: string, body: unknown) => socket.send({ op: "ext", ns: HOST_NS, type, body });

  async function serve(call: HostCall) {
    const t0 = Date.now();
    const end = (status: "ok" | HostErrorCode, message?: string) => o.onCall?.({ call, status, message, ms: Date.now() - t0 });
    const refuse = (error: HostError) => {
      send("error", { callId: call.callId, error: { code: error.code, message: error.message.slice(0, HOST_MAX_MESSAGE_CHARS) } } satisfies HostFailure);
      end(error.code, error.message);
    };
    const denied = authorizeHostCall(operations, call.operation, call.params);
    if (denied) return refuse(denied);
    const ac = new AbortController();
    running.set(call.callId, ac);
    try {
      const result = await operations[call.operation]!.handler(call.params, {
        callId: call.callId,
        threadId: call.threadId,
        machineId: call.machineId,
        operation: call.operation,
        signal: ac.signal,
        emit: (data) => {
          if (!ac.signal.aborted) send("chunk", { callId: call.callId, data } satisfies HostChunk);
        },
      });
      if (ac.signal.aborted) return end("host.cancelled"); // the caller already has its answer
      send("result", { callId: call.callId, result: result ?? null } satisfies HostResult);
      end("ok");
    } catch (e) {
      if (ac.signal.aborted) return end("host.cancelled");
      refuse({ code: e instanceof HostCallError ? e.code : "host.failed", message: (e as Error).message || "the operation failed" });
    } finally {
      running.delete(call.callId);
    }
  }

  const info = (): HostOperationInfo[] => Object.entries(operations).map(([name, op]) => ({ name, description: op.description, params: op.params }));
  const register = () => socket.ext<HostRegisterResult>(HOST_NS, "register", { hostId, name: o.name, operations: info() } satisfies HostRegister);
  const ready = register().then((r) => {
    if ("error" in r) throw new Error(r.error);
  });
  // A socket that reconnected is a new one to the control plane: registering again covers it.
  const timer = setInterval(() => !stopped && void register(), o.refreshMs ?? 10_000);

  return {
    hostId,
    ready,
    socket,
    setOperations(ops) {
      operations = ops;
      void register();
    },
    stop() {
      stopped = true;
      clearInterval(timer);
      for (const ac of running.values()) ac.abort();
      send("unregister", { hostId });
      setTimeout(() => socket.close(), 0);
    },
  };
}

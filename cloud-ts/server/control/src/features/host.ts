import type { Ext, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type {
  HostCall,
  HostCancel,
  HostChunk,
  HostError,
  HostErrorCode,
  HostFailure,
  HostInfo,
  HostOperationInfo,
  HostRegister,
  HostRegisterResult,
  HostResult,
  MachineHostCall,
  MachineHostCancel,
  MachineHostList,
  MachineHostListResult,
} from "@cloud-ts/protocol/ext/host";
import {
  HOST_DEFAULT_TIMEOUT_MS,
  HOST_MAX_MESSAGE_CHARS,
  HOST_MAX_PARAMS_BYTES,
  HOST_MAX_PENDING_PER_MACHINE,
  HOST_MAX_TIMEOUT_MS,
  HOST_NS,
  HOST_OPERATION_RE,
} from "@cloud-ts/protocol/ext/host";
import { perControl } from "./per-control.ts";
import type { Feature, FeatureCtx, LiveClient, Routes } from "./types.ts";

// Host calls: carries a call from a machine to a client of the thread's owner that registered
// as a host, and the answer back. The control plane is a careful carrier, not the judge:
//
// - A machine may only call for a session of a thread that runs on that machine.
// - The call goes only to a host registered by the thread's owner (same user, same team).
// - Only operations the host listed when it registered are carried (nothing listed: nothing
//   carried). The host checks every call again itself; see packages/client/src/host.ts.
// - An answer counts only from the socket the call went to, and only once.

type HostEntry = { hostId: string; name: string; operations: HostOperationInfo[]; client: LiveClient; userId: string | null; teamId: string | null; since: number };
type Pending = {
  id: string; // the id the host sees
  machineId: string;
  machineCallId: string;
  host: HostEntry;
  threadId: string;
  operation: string;
  startedAt: number;
  timer: Timer;
  /** Ends the hold that keeps the control plane in memory while the call waits. */
  release: () => void;
};

const json = (v: unknown, status = 200) => Response.json(v, { status });
const cap = (s: string) => (s.length > HOST_MAX_MESSAGE_CHARS ? `${s.slice(0, HOST_MAX_MESSAGE_CHARS - 1)}…` : s);

export function hostFeature(): Feature {
  let ctx!: FeatureCtx;
  const hosts: HostEntry[] = [];
  const calls = new Map<string, Pending>();
  const byMachineCall = new Map<string, string>(); // `${machineId} ${machineCallId}` -> id
  const bySession = new Map<string, string>(); // sessionId -> threadId

  function threadOf(sessionId: string): ThreadInfo | undefined {
    let id = bySession.get(sessionId);
    if (!id) {
      id = ctx.control.listThreads().find((t) => t.sessionId === sessionId)?.id;
      if (id) bySession.set(sessionId, id);
    }
    return id ? ctx.control.getThread(id) : undefined;
  }

  /** The host a thread's calls go to: the owner's most recently registered one. */
  function hostFor(t: ThreadInfo): HostEntry | undefined {
    return hosts
      .filter((h) => h.userId === (t.createdBy ?? null) && (!t.teamId || h.teamId === t.teamId))
      .sort((a, b) => b.since - a.since)[0];
  }

  const toMachine = (machineId: string, type: string, body: unknown, id?: string) => ctx.sendToMachine(machineId, { op: "ext", ns: HOST_NS, type, id, body });
  const toHost = (h: HostEntry, type: string, body: unknown) => h.client.send({ op: "ext", ns: HOST_NS, type, body });

  function refuse(machineId: string, callId: string, code: HostErrorCode, message: string, audit?: { threadId: string; operation: string }) {
    toMachine(machineId, "error", { callId, error: { code, message } } satisfies HostFailure);
    if (audit) record(null, machineId, audit.threadId, null, audit.operation, code, 0);
  }

  function record(id: string | null, machineId: string, threadId: string, hostId: string | null, operation: string, status: string, ms: number) {
    const t = ctx.control.getThread(threadId);
    ctx.sql.run(
      "INSERT INTO host_calls (id, thread_id, machine_id, host_id, owner_id, operation, status, ms, ts) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      id ?? newId("hc"), threadId, machineId, hostId, t?.createdBy ?? null, operation, status, ms, Date.now(),
    ); // prettier-ignore
  }

  /** End a call: forget it, log it, and (unless the answer was already relayed) tell the machine. */
  function finish(p: Pending, status: string, error?: HostError) {
    if (!calls.delete(p.id)) return;
    clearTimeout(p.timer);
    p.release();
    byMachineCall.delete(`${p.machineId} ${p.machineCallId}`);
    record(p.id, p.machineId, p.threadId, p.host.hostId, p.operation, status, Date.now() - p.startedAt);
    if (error) toMachine(p.machineId, "error", { callId: p.machineCallId, error } satisfies HostFailure);
  }

  function onCall(machineId: string, b: MachineHostCall) {
    if (!b || typeof b.callId !== "string") return;
    const t = typeof b.sessionId === "string" ? threadOf(b.sessionId) : undefined;
    // Whatever the machine names is a claim: the session must belong to a thread placed on it.
    if (!t || t.machineId !== machineId) return refuse(machineId, b.callId, "host.unknown_session", "the call names no chat on this machine");
    const audit = { threadId: t.id, operation: String(b.operation).slice(0, 64) };
    if (typeof b.operation !== "string" || !HOST_OPERATION_RE.test(b.operation)) return refuse(machineId, b.callId, "host.bad_request", "bad operation name", audit);
    const params = b.params ?? {};
    if (typeof params !== "object" || Array.isArray(params) || JSON.stringify(params).length > HOST_MAX_PARAMS_BYTES)
      return refuse(machineId, b.callId, "host.bad_request", "params must be an object of at most 16 KiB", audit);
    if ([...calls.values()].filter((c) => c.machineId === machineId).length >= HOST_MAX_PENDING_PER_MACHINE)
      return refuse(machineId, b.callId, "host.limit", "too many host calls are waiting", audit);
    const host = hostFor(t);
    if (!host) return refuse(machineId, b.callId, "host.offline", "no computer of this chat's owner is connected as a host", audit);
    if (!host.operations.some((o) => o.name === b.operation))
      return refuse(machineId, b.callId, "host.denied", `${b.operation} is not an operation this host allows from Cloud`, audit);
    const timeoutMs = Math.min(Math.max(Number(b.timeoutMs) || HOST_DEFAULT_TIMEOUT_MS, 1), HOST_MAX_TIMEOUT_MS);
    const id = newId("hc");
    // The call and its timeout live in memory: stay there until it ends (a no-op on a long-lived process).
    let release!: () => void;
    ctx.waitUntil(new Promise<void>((r) => (release = r)));
    const p: Pending = {
      release,
      id,
      machineId,
      machineCallId: b.callId,
      host,
      threadId: t.id,
      operation: b.operation,
      startedAt: Date.now(),
      timer: setTimeout(() => {
        toHost(host, "cancel", { callId: id, reason: "timeout" } satisfies HostCancel);
        finish(p, "host.timeout", { code: "host.timeout", message: `the host did not answer within ${timeoutMs} ms` });
      }, timeoutMs),
    };
    calls.set(id, p);
    byMachineCall.set(`${machineId} ${b.callId}`, id);
    toHost(host, "call", { callId: id, threadId: t.id, machineId, operation: b.operation, params, timeoutMs } satisfies HostCall);
  }

  function dropHost(h: HostEntry, why: string) {
    const i = hosts.indexOf(h);
    if (i >= 0) hosts.splice(i, 1);
    for (const p of [...calls.values()]) if (p.host === h) finish(p, "host.offline", { code: "host.offline", message: why });
  }

  const routes: Routes = {
    /** The caller's own connected hosts. */
    "GET /v1/host/hosts": (_req, rc) =>
      json({
        hosts: hosts
          .filter((h) => h.userId === (rc.principal?.userId ?? null))
          .map((h) => ({ hostId: h.hostId, name: h.name, operations: h.operations, since: h.since }) satisfies HostInfo),
      }),
    /** The log of calls into the caller's computers, newest first; `?thread=` narrows it. */
    "GET /v1/host/calls": (_req, rc) => {
      const thread = rc.url.searchParams.get("thread");
      const rows = ctx.sql.all(
        `SELECT id, thread_id AS threadId, machine_id AS machineId, host_id AS hostId, operation, status, ms, ts FROM host_calls
         WHERE owner_id IS ? AND (? IS NULL OR thread_id = ?) ORDER BY ts DESC LIMIT 200`,
        rc.principal?.userId ?? null, thread, thread,
      ); // prettier-ignore
      return json({ calls: rows });
    },
  };

  return {
    name: "host",
    // A host's registration is its socket's standing state: kept with the socket where memory is dropped.
    stickyExt: { ns: HOST_NS, keep: ["register"], drop: { unregister: "register" } },
    init(c) {
      ctx = c;
      c.sql.exec(`
        CREATE TABLE IF NOT EXISTS host_calls (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, machine_id TEXT NOT NULL, host_id TEXT,
          owner_id TEXT, operation TEXT NOT NULL, status TEXT NOT NULL, ms INTEGER NOT NULL, ts INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS host_calls_owner ON host_calls (owner_id, ts);
      `);
    },
    routes: () => routes,
    onThreadCreated(t) {
      bySession.set(t.sessionId, t.id);
    },
    onMachineExt(machineId, msg: Ext) {
      if (msg.ns !== HOST_NS) return;
      if (msg.type === "call") return onCall(machineId, msg.body as MachineHostCall);
      if (msg.type === "cancel") {
        const id = byMachineCall.get(`${machineId} ${(msg.body as MachineHostCancel)?.callId}`);
        const p = id ? calls.get(id) : undefined;
        if (!p) return;
        toHost(p.host, "cancel", { callId: p.id, reason: "cancelled" } satisfies HostCancel);
        return finish(p, "host.cancelled", { code: "host.cancelled", message: "the call was cancelled" });
      }
      if (msg.type === "list" && msg.id) {
        const t = threadOf((msg.body as MachineHostList)?.sessionId);
        const h = t && t.machineId === machineId ? hostFor(t) : undefined;
        toMachine(machineId, "list.result", { online: !!h, operations: h?.operations ?? [] } satisfies MachineHostListResult, msg.id);
      }
    },
    onClientExt(client, msg: Ext) {
      if (msg.ns !== HOST_NS) return;
      const reply = (body: HostRegisterResult) => msg.id && client.send({ op: "ext", ns: HOST_NS, type: `${msg.type}.result`, id: msg.id, body });
      switch (msg.type) {
        case "register": {
          const b = msg.body as HostRegister;
          if (!b || typeof b.hostId !== "string" || !b.hostId || b.hostId.length > 128 || !Array.isArray(b.operations)) return reply({ error: "bad host registration" });
          const operations = b.operations
            .filter((o) => o && typeof o.name === "string" && HOST_OPERATION_RE.test(o.name))
            .slice(0, 256)
            .map((o) => ({ name: o.name, description: typeof o.description === "string" ? cap(o.description) : undefined, params: Array.isArray(o.params) ? o.params.map(String).slice(0, 64) : undefined }));
          const userId = client.principal?.userId ?? null;
          const same = hosts.find((h) => h.client === client && h.hostId === b.hostId);
          if (same) {
            // A refresh from the same socket: the allowlist may have changed, the calls stay.
            same.operations = operations;
            same.name = b.name ?? same.name;
          } else {
            // The same computer on a new socket replaces its old registration.
            for (const h of hosts.filter((x) => x.userId === userId && x.hostId === b.hostId)) dropHost(h, "the host reconnected");
            hosts.push({ hostId: b.hostId, name: String(b.name ?? b.hostId).slice(0, 128), operations, client, userId, teamId: client.principal?.teamId ?? null, since: Date.now() });
          }
          return reply({ ok: true, hostId: b.hostId });
        }
        case "unregister": {
          const h = hosts.find((x) => x.client === client && x.hostId === (msg.body as { hostId?: string })?.hostId);
          if (h) dropHost(h, "the host stopped serving calls");
          return;
        }
        case "chunk":
        case "result":
        case "error": {
          const b = msg.body as HostChunk | HostResult | HostFailure;
          const p = b && typeof b.callId === "string" ? calls.get(b.callId) : undefined;
          if (!p || p.host.client !== client) return; // not the socket the call went to, or already answered
          if (msg.type === "chunk") return void toMachine(p.machineId, "chunk", { callId: p.machineCallId, data: (b as HostChunk).data } satisfies HostChunk);
          if (msg.type === "result") {
            toMachine(p.machineId, "result", { callId: p.machineCallId, result: (b as HostResult).result } satisfies HostResult);
            return finish(p, "ok");
          }
          const e = (b as HostFailure).error;
          const code = (typeof e?.code === "string" && e.code.startsWith("host.") ? e.code : "host.failed") as HostErrorCode;
          return finish(p, code, { code, message: cap(String(e?.message ?? "the host refused the call")) });
        }
      }
    },
    onClientClose(client) {
      for (const h of hosts.filter((x) => x.client === client)) dropHost(h, "the host disconnected");
    },
    shutdown() {
      for (const p of calls.values()) clearTimeout(p.timer);
      calls.clear();
    },
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const host = perControl(hostFeature);

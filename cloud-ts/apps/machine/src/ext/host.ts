import { chmodSync, existsSync, mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, sep } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type {
  HostChunk,
  HostFailure,
  HostResult,
  HostSocketReply,
  HostSocketRequest,
  MachineHostCall,
  MachineHostCancel,
  MachineHostList,
  MachineHostListResult,
} from "@cloud-ts/protocol/ext/host";
import { HOST_NS } from "@cloud-ts/protocol/ext/host";
import type { McpServerEntry } from "../agents/types.ts";
import type { MachineApi, MachineExt } from "./types.ts";

// The machine's end of host calls. It listens on a unix socket (one JSON object per line, see
// HostSocketRequest) and gives every ACP session an MCP server entry (host-mcp.ts) that talks
// to that socket. A call goes to the control plane as an Ext; chunks and the answer come back
// the same way and are written to the socket that asked.
//
// Nothing is decided here: the control plane checks that the session is this machine's, and
// the person's computer decides what may be called.

type Conn = { write(s: string): void; buf: string; calls: Set<string> };
type Call = { conn: Conn; reqId: string };

const calls = new Map<string, Call>(); // callId -> who asked
const lists = new Map<string, (r: MachineHostListResult) => void>();
let server: { stop(force?: boolean): void } | null = null;
let sockPath = "";

/** The socket's path: under the machine home, or the temp folder when that path is too long for a socket. */
export function hostSocketPath(home: string, machineId: string): string {
  const p = join(home, ".cloud-ts", "host.sock");
  return Buffer.byteLength(p) <= 100 ? p : join(tmpdir(), `cloud-ts-host-${machineId}.sock`);
}

/** The session a caller means: the one it names, else the one whose folder holds the caller's. */
function sessionFor(api: MachineApi, req: { session?: string; cwd?: string }): string | null {
  if (req.session) return api.sessions.has(req.session) ? req.session : null;
  let best: string | null = null;
  let len = -1;
  for (const [id, s] of api.sessions) {
    if (req.cwd && (req.cwd === s.cwd || req.cwd.startsWith(s.cwd + sep)) && s.cwd.length > len) {
      best = id;
      len = s.cwd.length;
    }
  }
  return best;
}

function onLine(api: MachineApi, conn: Conn, line: string) {
  let req: HostSocketRequest;
  try {
    req = JSON.parse(line) as HostSocketRequest;
  } catch {
    return;
  }
  if (!req || typeof req.id !== "string") return;
  const answer = (r: HostSocketReply) => conn.write(`${JSON.stringify(r)}\n`);
  if (req.op === "cancel") {
    for (const [callId, c] of calls)
      if (c.conn === conn && c.reqId === req.id) api.send({ op: "ext", ns: HOST_NS, type: "cancel", body: { callId } satisfies MachineHostCancel });
    return;
  }
  const sessionId = sessionFor(api, req);
  if (!sessionId) return answer({ id: req.id, type: "error", error: { code: "host.unknown_session", message: "the call names no chat on this machine" } });
  if (req.op === "list") {
    const id = newId("hl");
    const timer = setTimeout(() => lists.get(id)?.({ online: false, operations: [] }), 10_000);
    lists.set(id, (r) => {
      clearTimeout(timer);
      lists.delete(id);
      answer({ id: req.id, type: "result", result: r });
    });
    return api.send({ op: "ext", ns: HOST_NS, type: "list", id, body: { sessionId } satisfies MachineHostList });
  }
  if (req.op === "call") {
    const callId = newId("mc");
    calls.set(callId, { conn, reqId: req.id });
    conn.calls.add(callId);
    const body: MachineHostCall = { callId, sessionId, operation: req.operation, params: req.params ?? {}, timeoutMs: req.timeoutMs };
    return api.send({ op: "ext", ns: HOST_NS, type: "call", body });
  }
}

export const host: MachineExt = {
  ns: HOST_NS,
  init(api) {
    sockPath = hostSocketPath(api.home, api.machineId);
    mkdirSync(dirname(sockPath), { recursive: true });
    if (existsSync(sockPath)) rmSync(sockPath);
    server = Bun.listen<Conn>({
      unix: sockPath,
      socket: {
        open(s) {
          s.data = { write: (t) => void s.write(t), buf: "", calls: new Set() };
        },
        data(s, d) {
          const c = s.data;
          c.buf += d.toString();
          let nl: number;
          while ((nl = c.buf.indexOf("\n")) >= 0) {
            const line = c.buf.slice(0, nl).trim();
            c.buf = c.buf.slice(nl + 1);
            if (line) onLine(api, c, line);
          }
        },
        close(s) {
          // A caller that went away no longer wants its answers.
          for (const callId of s.data?.calls ?? []) {
            if (calls.delete(callId)) api.send({ op: "ext", ns: HOST_NS, type: "cancel", body: { callId } satisfies MachineHostCancel });
          }
        },
        error() {},
      },
    });
    chmodSync(sockPath, 0o600); // only the machine user (the harness) may call
  },
  handle(msg: Ext) {
    if (msg.type === "list.result" && msg.id) return lists.get(msg.id)?.(msg.body as MachineHostListResult);
    const b = msg.body as HostChunk | HostResult | HostFailure;
    const c = b && calls.get(b.callId);
    if (!c) return;
    if (msg.type === "chunk") return c.conn.write(`${JSON.stringify({ id: c.reqId, type: "chunk", data: (b as HostChunk).data } satisfies HostSocketReply)}\n`);
    calls.delete(b.callId);
    c.conn.calls.delete(b.callId);
    if (msg.type === "result") c.conn.write(`${JSON.stringify({ id: c.reqId, type: "result", result: (b as HostResult).result } satisfies HostSocketReply)}\n`);
    else if (msg.type === "error") c.conn.write(`${JSON.stringify({ id: c.reqId, type: "error", error: (b as HostFailure).error } satisfies HostSocketReply)}\n`);
  },
  mcpServers(cwd, api): McpServerEntry[] {
    // From source the MCP server is its own file; in the compiled binary (no files beside it)
    // it is this same binary with a name (entry.ts). CLOUD_TS_HOST_MCP overrides both.
    const compiled = import.meta.dir.startsWith("/$bunfs");
    const cmd = process.env.CLOUD_TS_HOST_MCP?.split(" ") ?? (compiled ? [process.execPath, "host-mcp"] : [process.execPath, join(import.meta.dir, "host-mcp.ts")]);
    return [
      {
        name: "cmux-host",
        command: cmd[0]!,
        args: cmd.slice(1),
        env: [
          { name: "CLOUD_TS_HOST_SOCK", value: sockPath || hostSocketPath(api.home, api.machineId) },
          { name: "CLOUD_TS_HOST_CWD", value: cwd },
        ],
      },
    ];
  },
  shutdown() {
    server?.stop(true);
    if (sockPath) rmSync(sockPath, { force: true });
  },
};

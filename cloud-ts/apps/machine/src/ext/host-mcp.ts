// A stdio MCP server the harness on a machine is configured with (see ext/host.ts). It gives
// the agent two tools: `host_operations` lists what the person's computer allows from Cloud,
// and `host_call` calls one. It only talks to the machine's host-call socket; what is allowed
// is decided on the person's computer, never here.
//
// Env: CLOUD_TS_HOST_SOCK (the socket), CLOUD_TS_HOST_CWD (the session's folder), and
// optionally CLOUD_TS_HOST_SESSION (the session id, when the launcher knows it).

import { connect } from "node:net";
import type { HostSocketReply, HostSocketRequest, MachineHostListResult } from "../../../../packages/protocol/src/ext/host.ts";

type Rpc = { jsonrpc: "2.0"; id?: number | string; method?: string; params?: Record<string, unknown> };

const sockPath = process.env.CLOUD_TS_HOST_SOCK ?? "";
const who = { session: process.env.CLOUD_TS_HOST_SESSION || undefined, cwd: process.env.CLOUD_TS_HOST_CWD ?? process.cwd() };
const out = (o: unknown) => process.stdout.write(`${JSON.stringify(o)}\n`);
const cancels = new Map<number | string, () => void>(); // MCP request id -> cancel its host call

/** One request on a fresh socket connection; `onChunk` sees streamed parts. `cancel` gives up. */
function ask(req: HostSocketRequest, onChunk: (data: unknown) => void): { done: Promise<HostSocketReply>; cancel(): void } {
  const s = connect(sockPath);
  const done = new Promise<HostSocketReply>((resolve) => {
    let buf = "";
    const end = (r: HostSocketReply) => {
      resolve(r);
      s.end();
    };
    s.on("connect", () => s.write(`${JSON.stringify(req)}\n`));
    s.on("data", (d) => {
      buf += d;
      let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const m = JSON.parse(buf.slice(0, nl)) as HostSocketReply;
        buf = buf.slice(nl + 1);
        if (m.type === "chunk") onChunk(m.data);
        else end(m);
      }
    });
    s.on("error", (e) => resolve({ id: req.id, type: "error", error: { code: "host.offline", message: `the host-call socket is not available: ${e.message}` } }));
    s.on("close", () => resolve({ id: req.id, type: "error", error: { code: "host.offline", message: "the host-call socket closed" } }));
  });
  return { done, cancel: () => s.write(`${JSON.stringify({ id: req.id, op: "cancel" } satisfies HostSocketRequest)}\n`) };
}

const TOOLS = [
  {
    name: "host_operations",
    description: "List the operations the person's own computer allows this Cloud chat to call, and whether that computer is connected.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "host_call",
    description:
      "Call an operation on the person's own computer (not this Cloud machine). Only operations listed by host_operations work; ids must be \"current\".",
    inputSchema: {
      type: "object",
      properties: {
        operation: { type: "string", description: "Operation name, e.g. notification.create" },
        params: { type: "object", description: "The operation's fields" },
        timeout_ms: { type: "number", description: "How long to wait for the answer (default 15000)" },
      },
      required: ["operation"],
    },
  },
];

async function callTool(id: number | string, name: string, args: Record<string, unknown>, progressToken: unknown) {
  const text = (t: string, isError = false) => out({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: t }], isError } });
  if (name === "host_operations") {
    const r = await ask({ id: "1", op: "list", ...who }, () => {}).done;
    if (r.type === "error") return text(`${r.error.code}: ${r.error.message}`, true);
    return text(JSON.stringify((r as { result: MachineHostListResult }).result));
  }
  if (name !== "host_call") return out({ jsonrpc: "2.0", id, error: { code: -32602, message: `unknown tool ${name}` } });
  const chunks: unknown[] = [];
  const a = ask(
    { id: "1", op: "call", ...who, operation: String(args.operation ?? ""), params: (args.params ?? {}) as Record<string, unknown>, timeoutMs: Number(args.timeout_ms) || undefined },
    (data) => {
      chunks.push(data);
      if (progressToken !== undefined)
        out({ jsonrpc: "2.0", method: "notifications/progress", params: { progressToken, progress: chunks.length, message: typeof data === "string" ? data : JSON.stringify(data) } });
    },
  );
  cancels.set(id, a.cancel);
  const r = await a.done;
  cancels.delete(id);
  if (r.type === "error") return text(`${r.error.code}: ${r.error.message}`, true);
  const result = (r as { result: unknown }).result;
  text(JSON.stringify(chunks.length ? { chunks, result } : (result ?? null)));
}

function onMessage(m: Rpc) {
  if (m.method === "notifications/cancelled") return cancels.get((m.params?.requestId ?? "") as string)?.();
  if (m.id === undefined || !m.method) return; // other notifications
  switch (m.method) {
    case "initialize":
      return out({
        jsonrpc: "2.0",
        id: m.id,
        result: { protocolVersion: m.params?.protocolVersion ?? "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "cmux-host", version: "1" } },
      });
    case "ping":
      return out({ jsonrpc: "2.0", id: m.id, result: {} });
    case "tools/list":
      return out({ jsonrpc: "2.0", id: m.id, result: { tools: TOOLS } });
    case "tools/call": {
      const p = m.params ?? {};
      const meta = (p._meta ?? {}) as { progressToken?: unknown };
      return void callTool(m.id, String(p.name), (p.arguments ?? {}) as Record<string, unknown>, meta.progressToken);
    }
    default:
      return out({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: `unknown method ${m.method}` } });
  }
}

let buf = "";
process.stdin.on("data", (d) => {
  buf += d;
  let nl: number;
  while ((nl = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    try {
      onMessage(JSON.parse(line) as Rpc);
    } catch {
      // not JSON: ignore the line
    }
  }
});
process.stdin.on("end", () => process.exit(0));

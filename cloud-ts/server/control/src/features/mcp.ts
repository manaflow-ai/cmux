import type { ToControl } from "@cloud-ts/protocol";
import { CloudClient } from "../../../../packages/client/src/index.ts";
import { handleMcpBody, MCP_SERVER_NAME, MCP_SERVER_VERSION } from "../../../../packages/client/src/mcp.ts";
import { Ops } from "../../../../packages/client/src/ops.ts";
import { visibleTo } from "../control.ts";
import type { Feature, FeatureCtx, RequestCtx, RouteRequest } from "./types.ts";

// MCP over streamable HTTP at /mcp: the same tools as `cloud-ts mcp` (packages/client/src/mcp.ts).
// Stateless: each POST carries one JSON-RPC message (or a batch) and gets a JSON answer, so it
// runs the same on Bun and on a Worker. Every tool call goes back through this server's own
// HTTP API with the caller's credentials, so ownership and team scope are decided in one place.

/** A held request must answer before the HTTP server's idle timeout (Bun's default is 10 s). */
const MAX_WAIT_MS = 8_000;
const MAX_BODY_BYTES = 256 * 1024;

const rpcError = (status: number, code: number, message: string) =>
  Response.json({ jsonrpc: "2.0", id: null, error: { code, message } }, { status });

function opsFor(req: Request, rc: RequestCtx, ctx: FeatureCtx): Ops {
  const baseUrl = ctx.env.CLOUD_TS_MCP_UPSTREAM ?? rc.url.origin;
  const pass = ["authorization", "cookie"].flatMap((h) => (req.headers.get(h) ? [[h, req.headers.get(h)!] as const] : []));
  const token = rc.url.searchParams.get("token");
  const client = new CloudClient({
    baseUrl,
    fetch: ((input: string | URL | Request, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      for (const [k, v] of pass) headers.set(k, v);
      const u = new URL(String(input instanceof Request ? input.url : input));
      if (token && !pass.length) u.searchParams.set("token", token);
      return fetch(u, { ...init, headers });
    }) as typeof fetch,
  });
  return new Ops(client, {
    maxWaitMs: MAX_WAIT_MS,
    watch: "poll",
    sendLive: async (m: ToControl) => {
      // The only live message a tool sends. The thread was already resolved through the API as
      // this caller; check once more here because this path skips it.
      if (m.op !== "permission") throw new Error(`unsupported live message ${m.op}`);
      const t = ctx.control.getThread(m.threadId);
      if (!t || !visibleTo(rc.principal, t.teamId)) throw new Error("not found");
      ctx.control.permission(m.threadId, m.requestId, m.optionId);
    },
  });
}

async function post(req: RouteRequest, rc: RequestCtx, ctx: FeatureCtx): Promise<Response> {
  const raw = await req.text();
  if (raw.length > MAX_BODY_BYTES) return rpcError(413, -32600, "request too large");
  let body: unknown;
  try {
    body = JSON.parse(raw);
  } catch {
    return rpcError(400, -32700, "parse error");
  }
  const answer = await handleMcpBody(opsFor(req, rc, ctx), body);
  if (answer === null) return new Response(null, { status: 202 });
  return Response.json(answer);
}

const noStream = () =>
  Response.json(
    { jsonrpc: "2.0", id: null, error: { code: -32000, message: "this server answers each POST with JSON; it opens no stream" } },
    { status: 405, headers: { allow: "POST" } },
  );

export const mcp: Feature = {
  name: "mcp",
  routes: (ctx) => ({
    "POST /mcp": (req, rc) => post(req, rc, ctx),
    "GET /mcp": noStream,
    "DELETE /mcp": noStream,
    "GET /v1/mcp": {
      public: true,
      handler: () => Response.json({ name: MCP_SERVER_NAME, version: MCP_SERVER_VERSION, endpoint: "/mcp", transport: "streamable-http" }),
    },
  }),
};

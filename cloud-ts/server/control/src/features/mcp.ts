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

/**
 * The longest one tool call may wait (chat_start/chat_send with wait, chat_state with wait_s).
 * A wait outlives any HTTP idle timeout between here and the caller because the response is
 * streamed: JSON may start with whitespace, so a space goes out every few seconds until the
 * answer is ready. Override: CLOUD_TS_MCP_MAX_WAIT_S.
 */
const DEFAULT_MAX_WAIT_S = 15 * 60;
const KEEPALIVE_MS = 4_000;
const MAX_BODY_BYTES = 256 * 1024;

const rpcError = (status: number, code: number, message: string) =>
  Response.json({ jsonrpc: "2.0", id: null, error: { code, message } }, { status });

function opsFor(req: Request, rc: RequestCtx, ctx: FeatureCtx, signal: AbortSignal): Ops {
  const baseUrl = ctx.env.CLOUD_TS_MCP_UPSTREAM ?? rc.url.origin;
  const pass = ["authorization", "cookie", "x-cmux-team"].flatMap((h) => (req.headers.get(h) ? [[h, req.headers.get(h)!] as const] : []));
  // Answered in process (edge): the caller is whoever the front already named on this request.
  const local = ctx.localFetch?.bind(ctx);
  if (local) req.headers.forEach((v, h) => h.startsWith("x-cloud-ts-") && pass.push([h, v] as const));
  const token = rc.url.searchParams.get("token");
  const client = new CloudClient({
    baseUrl,
    fetch: ((input: string | URL | Request, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      for (const [k, v] of pass) headers.set(k, v);
      const u = new URL(String(input instanceof Request ? input.url : input));
      if (token && !req.headers.get("authorization")) u.searchParams.set("token", token);
      return local ? local(new Request(u, { ...init, headers })) : fetch(u, { ...init, headers });
    }) as typeof fetch,
  });
  return new Ops(client, {
    maxWaitMs: (Number(ctx.env.CLOUD_TS_MCP_MAX_WAIT_S) || DEFAULT_MAX_WAIT_S) * 1000,
    watch: "poll",
    signal,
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
  // Only a tool call can wait; everything else answers at once as plain JSON.
  const calls = (Array.isArray(body) ? body : [body]).some((m) => (m as { method?: unknown } | null)?.method === "tools/call");
  const gone = new AbortController();
  const answer = handleMcpBody(opsFor(req, rc, ctx, gone.signal), body);
  if (!calls) {
    const a = await answer;
    return a === null ? new Response(null, { status: 202 }) : Response.json(a);
  }
  const enc = new TextEncoder();
  let beat: Timer | null = null;
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      beat = setInterval(() => c.enqueue(enc.encode(" ")), KEEPALIVE_MS);
      const end = (text: string) => {
        if (beat) clearInterval(beat);
        beat = null;
        if (gone.signal.aborted) return;
        c.enqueue(enc.encode(text));
        c.close();
      };
      answer.then(
        (a) => end(JSON.stringify(a)),
        (e) => end(JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32603, message: String((e as Error).message) } })),
      );
    },
    // The caller went away: stop waiting on its behalf.
    cancel() {
      if (beat) clearInterval(beat);
      beat = null;
      gone.abort();
    },
  });
  return new Response(stream, { headers: { "content-type": "application/json", "cache-control": "no-store" } });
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

// A loopback relay for the model route, for machines that start from an image.
//
// A harness reads its model base URL and token from its environment once, when its process
// starts. On a machine made from an image, harnesses are warm before the machine knows who it
// is, and the route's token is new on every boot and resume; with the route's values in the
// harness environment, every warm harness had to be thrown away and started again (about 2 s)
// each time they arrived. So with CLOUD_TS_MODEL_PROXY=1 the harness environment is fixed for
// the life of the image: it names this relay on 127.0.0.1, and the relay holds the route's
// current base URL and token in memory and puts them on each request. A new token then
// reaches running harnesses too. The route token is not a model credential: that never
// leaves the control plane.

import { MODEL_ROUTE_ENV_KEYS } from "@cloud-ts/protocol/ext/model-route";

type RouteKey = (typeof MODEL_ROUTE_ENV_KEYS)[number];
type Family = { prefix: string; base: RouteKey; token: RouteKey };
const FAMILIES: Family[] = [
  { prefix: "/anthropic", base: "ANTHROPIC_BASE_URL", token: "ANTHROPIC_AUTH_TOKEN" },
  { prefix: "/openai", base: "OPENAI_BASE_URL", token: "OPENAI_API_KEY" },
];
const DROP_REQUEST = new Set(["authorization", "x-api-key", "host", "connection", "content-length", "accept-encoding", "transfer-encoding"]);
/** How long after a wake requests avoid kept connections: longer than any pool keeps an idle one. */
const WAKE_FRESH_MS = 5 * 60_000;
const DROP_RESPONSE = new Set(["content-encoding", "content-length", "transfer-encoding", "connection"]);

export type ModelProxy = {
  /** Loopback port the relay listens on (excluded from user workload listening ports). */
  readonly port: number;
  /** Takes a route value (base URL or token) out of the env path. False when `key` is not one of the route's. */
  take(key: string, value: string): boolean;
  /**
   * The machine just woke from a pause. Connections the relay kept open to the route died with
   * the pause, and a request written to one waits for a timeout (seen: a first reply 60 s late
   * after a resume). So for a while after a wake every request opens its own connection.
   */
  woke(): void;
  stop(): void;
};

/**
 * Starts the relay and points this process's env (which harnesses inherit) at it. Call before
 * any harness starts. Null when CLOUD_TS_MODEL_PROXY is not set: the route's values then go
 * into the env as they arrive.
 */
export function startModelProxy(env: Record<string, string | undefined> = process.env): ModelProxy | null {
  if (!env.CLOUD_TS_MODEL_PROXY || env.CLOUD_TS_MODEL_PROXY === "0") return null;
  return (active = start(env));
}

const dbg = (s: string) => {
  if (process.env.CLOUD_TS_DEBUG) process.stderr.write(`[model-proxy ${new Date().toISOString().slice(11, 23)}] ${s}\n`);
};

let active: ModelProxy | null = null;
/** The relay of this process, when it runs one. */
export const modelProxy = () => active;

function start(env: Record<string, string | undefined>): ModelProxy {
  const route = new Map<RouteKey, string>();
  const warmed = new Set<string>();
  let freshUntil = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: Number(env.CLOUD_TS_MODEL_PROXY_PORT ?? 0),
    idleTimeout: 255,
    async fetch(req, srv) {
      const url = new URL(req.url);
      const f = FAMILIES.find((x) => url.pathname === x.prefix || url.pathname.startsWith(`${x.prefix}/`));
      const base = f && route.get(f.base);
      const token = f && route.get(f.token);
      if (!f || !base || !token)
        return Response.json({ type: "error", error: { type: "api_error", message: "This machine has no model route yet." } }, { status: 503 });
      srv.timeout(req, 0); // a model call can be silent for longer than any idle limit
      const headers = new Headers();
      req.headers.forEach((v, k) => {
        if (!DROP_REQUEST.has(k)) headers.set(k, v);
      });
      headers.set("authorization", `Bearer ${token}`);
      headers.set("accept-encoding", "identity");
      const body = req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer();
      const t = performance.now();
      dbg(`${req.method} ${url.pathname} in${Date.now() < freshUntil ? " (fresh connection)" : ""}`);
      let up: Response;
      try {
        up = await fetch(base + url.pathname.slice(f.prefix.length) + url.search, {
          method: req.method,
          headers,
          body,
          signal: req.signal,
          redirect: "manual",
          ...(Date.now() < freshUntil ? { keepalive: false } : {}),
        });
      } catch (e) {
        dbg(`${url.pathname} failed after ${Math.round(performance.now() - t)} ms: ${(e as Error).name}`);
        return Response.json({ type: "error", error: { type: "api_error", message: "This machine could not reach its model route." } }, { status: 502 });
      }
      dbg(`${url.pathname} ${up.status} headers after ${Math.round(performance.now() - t)} ms`);
      const out = new Headers();
      up.headers.forEach((v, k) => {
        if (!DROP_RESPONSE.has(k)) out.set(k, v);
      });
      return new Response(up.body, { status: up.status, headers: out });
    },
  });
  const local = `http://127.0.0.1:${server.port}`;
  for (const f of FAMILIES) {
    env[f.base] = local + f.prefix;
    env[f.token] = "cloud-ts-model-route"; // a placeholder: the relay puts the real route token on each request
  }
  return {
    port: server.port!,
    take(key, value) {
      if (!(MODEL_ROUTE_ENV_KEYS as readonly string[]).includes(key)) return false;
      route.set(key as RouteKey, value.replace(/\/+$/, ""));
      // Open the connection to the route now, so a chat's first model call does not pay for the handshake.
      if (/^https?:/.test(value)) {
        const origin = new URL(value).origin;
        if (!warmed.has(origin)) {
          warmed.add(origin);
          fetch(`${origin}/v1/health`, { method: "HEAD" }).then((r) => void r.body?.cancel(), () => void warmed.delete(origin));
        }
      }
      return true;
    },
    woke() {
      freshUntil = Date.now() + WAKE_FRESH_MS;
      warmed.clear();
    },
    stop: () => void server.stop(true),
  };
}

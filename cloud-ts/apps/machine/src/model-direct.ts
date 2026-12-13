// The machine's own relay for a login the provider takes only from where the agent runs.
//
// A ChatGPT plan's backend answers a hosted control plane's address with a block page, so that login cannot stay
// behind the model route. The first Cloud puts it in the agent's own environment on the machine. Here it is held in
// this process's memory only: a session's harness is pointed at this relay on 127.0.0.1 (a base URL that names its
// thread, and a key made at this process's start), and the relay puts the thread's login on each call it passes on.
// So the login is never on disk, never in a harness's environment or command line, and a fresh one (the control
// plane sends it whenever its client sends it) reaches a running harness with no restart.
//
// A call whose thread has no usable login asks the control plane for it (`direct.needed`) and waits a short while:
// a restarted agent has none, and the control plane or the person's client sends it again.

import { randomBytes } from "node:crypto";
import type { MachineDirectLogin, MachineDirectNeeded } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_DIRECT_ENV, MODEL_ROUTE_THREAD_ENV } from "@cloud-ts/protocol/ext/model-route";

type Login = { upstream: string; headers: Record<string, string>; expiresAt?: number };

const DROP_REQUEST = new Set(["authorization", "x-api-key", "cookie", "host", "connection", "content-length", "accept-encoding", "transfer-encoding", "chatgpt-account-id", "x-cloud-ts-thread"]);
const DROP_RESPONSE = new Set(["content-encoding", "content-length", "transfer-encoding", "connection", "set-cookie"]);
const THREAD = /^[A-Za-z0-9_-]{1,80}$/;

const refused = (status: number, message: string) => Response.json({ error: { message, type: "authentication_error", code: "authentication_error" } }, { status });

export type ModelDirect = {
  /** The session env with the marker replaced by this relay's address and key; unchanged when it has none. */
  env(env: Record<string, string> | undefined): Record<string, string> | undefined;
  set(login: MachineDirectLogin): void;
  clear(threadId: string): void;
  /** Tells the control plane a thread's call has no usable login. */
  onNeeded: (n: MachineDirectNeeded) => void;
  /** Bound once a session uses it. */
  port(): number | undefined;
  stop(): void;
};

export function createModelDirect(o: { waitMs?: number; now?: () => number } = {}): ModelDirect {
  const now = o.now ?? Date.now;
  const waitMs = o.waitMs ?? 25_000;
  const key = `cmd_${randomBytes(24).toString("base64url")}`;
  const logins = new Map<string, Login>();
  const waiters = new Map<string, Set<() => void>>();
  let server: ReturnType<typeof Bun.serve> | undefined;

  const usable = (threadId: string): Login | "missing" | "expired" => {
    const l = logins.get(threadId);
    if (!l) return "missing";
    return l.expiresAt !== undefined && l.expiresAt < now() ? "expired" : l;
  };
  /** Resolves when a login for the thread arrives, or after the wait. */
  const arrival = (threadId: string, signal: AbortSignal) =>
    new Promise<void>((res) => {
      let set = waiters.get(threadId);
      if (!set) waiters.set(threadId, (set = new Set()));
      const end = () => {
        clearTimeout(timer);
        signal.removeEventListener("abort", end);
        set!.delete(end);
        if (!set!.size) waiters.delete(threadId);
        res();
      };
      const timer = setTimeout(end, waitMs);
      signal.addEventListener("abort", end);
      set.add(end);
    });

  const self: ModelDirect = {
    onNeeded: () => {},
    port: () => server?.port,
    env(env) {
      if (!env || !(MODEL_DIRECT_ENV in env)) return env;
      const { [MODEL_DIRECT_ENV]: family, ...rest } = env;
      const threadId = env[MODEL_ROUTE_THREAD_ENV];
      // Only the family this relay knows, for a thread that is named: anything else starts with no route at all,
      // and the harness says it has no login rather than using the machine's.
      if (family !== "openai" || !threadId || !THREAD.test(threadId)) return rest;
      server ??= serve();
      return { ...rest, OPENAI_BASE_URL: `http://127.0.0.1:${server.port}/t/${threadId}`, OPENAI_API_KEY: key };
    },
    set(l) {
      if (!THREAD.test(l.threadId) || !/^https:\/\/|^http:\/\/127\.0\.0\.1[:/]/.test(l.upstream)) return;
      logins.set(l.threadId, { upstream: l.upstream.replace(/\/+$/, ""), headers: { ...l.headers }, ...(l.expiresAt ? { expiresAt: l.expiresAt } : {}) });
      for (const go of [...(waiters.get(l.threadId) ?? [])]) go();
    },
    clear: (threadId) => void logins.delete(threadId),
    stop() {
      server?.stop(true);
      server = undefined;
      logins.clear();
    },
  };

  function serve() {
    return Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 255,
      async fetch(req, srv) {
        const url = new URL(req.url);
        const m = /^\/t\/([^/]+)(\/.*)?$/.exec(url.pathname);
        const auth = req.headers.get("authorization");
        if (!m || !THREAD.test(m[1]!) || auth !== `Bearer ${key}`) return refused(401, "This is not a model address of this machine.");
        const threadId = m[1]!;
        let login = usable(threadId);
        if (typeof login === "string") {
          self.onNeeded({ threadId, reason: login });
          await arrival(threadId, req.signal);
          login = usable(threadId);
        }
        if (typeof login === "string")
          return refused(401, login === "expired" ? "Your model login for this chat has expired. Send a fresh one to continue." : "This chat runs on your own model login, and this machine no longer holds it. Send it again to continue.");
        srv.timeout(req, 0); // a model call can be silent for longer than any idle limit
        const headers = new Headers();
        req.headers.forEach((v, k) => {
          if (!DROP_REQUEST.has(k)) headers.set(k, v);
        });
        for (const [k, v] of Object.entries(login.headers)) headers.set(k, v);
        headers.set("accept-encoding", "identity");
        const body = req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer();
        let up: Response;
        try {
          up = await fetch(login.upstream + (m[2] ?? "") + url.search, { method: req.method, headers, body, signal: req.signal, redirect: "manual" });
        } catch {
          // Not passed on: an error's text can carry request details.
          return Response.json({ error: { message: "This machine could not reach the model provider.", type: "api_error", code: "api_error" } }, { status: 502 });
        }
        // The provider refused the login: said to the control plane, which asks the person's client for a fresh one.
        if (up.status === 401) self.onNeeded({ threadId, reason: "rejected" });
        const out = new Headers();
        up.headers.forEach((v, k) => {
          if (!DROP_RESPONSE.has(k)) out.set(k, v);
        });
        return new Response(up.body, { status: up.status, headers: out });
      },
    });
  }
  return self;
}

/** This process's relay. */
export const modelDirect = createModelDirect();

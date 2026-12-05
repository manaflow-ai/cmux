import { createHash, randomBytes } from "node:crypto";
import type { AgentKind, Ext, MachineInfo, Principal, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type {
  CreateThreadModelFields,
  CredentialsUpdate,
  CredentialsUpdateResult,
  MachineDirectClear,
  MachineDirectLogin,
  MachineDirectNeeded,
  MachineEnvUpdate,
  ModelCredentials,
  ModelFamily,
  ModelLoginNeeded,
  ModelUsageGroup,
  ModelUsageGroupBy,
  ModelUsageResponse,
  ModelUsageRow,
  ModelUsageTotals,
} from "@cloud-ts/protocol/ext/model-route";
import { MODEL_DIRECT_ENV, MODEL_LOGIN_EVENT, MODEL_LOGIN_NEEDED_CODE, MODEL_ROUTE_NS, MODEL_ROUTE_THREAD_ENV, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { visibleTo } from "../control.ts";
import type { SqlValue } from "../sql.ts";
import { UsageMeter, type Usage } from "./model-route/meter.ts";
import {
  type Credential,
  downstreamHeaders,
  ownCredentials,
  platformCredentials,
  routeError,
  upstreamHeaders,
  upstreamUrl,
} from "./model-route/upstream.ts";
import { sealed, type Sealed } from "../seal.ts";
import { perControl } from "./per-control.ts";
import type { Feature, FeatureCtx, RouteHandler, Routes } from "./types.ts";

// The model route. A harness on a machine calls the model API at this control plane with a
// per-machine route token; the control plane swaps in the real credential (the platform's key,
// or the person's own login passed at thread start) and streams the answer straight back.
// No provider key or login is ever on the machine.
//
// Env (control plane):
//   CLOUD_TS_MODEL_ROUTE          auto (default): route a family when the platform has a credential for it; on: always; off
//   CLOUD_TS_MODEL_ROUTE_URL      public http(s) base of this control plane as machines reach it
//   CLOUD_TS_MODEL_ROUTE_TTL_MS   route token lease (default 1 h), renewed while the machine is in use
//   CLOUD_TS_MODEL_LOGIN_WAIT_MS  how long a model call of a thread on the person's own login waits for that login
//                                 to be sent again when it is not held (default 20 s; 0: no wait)
//   CLOUD_TS_ANTHROPIC_API_KEY | CLOUD_TS_ANTHROPIC_AUTH_TOKEN, CLOUD_TS_OPENAI_API_KEY    platform credentials
//   CLOUD_TS_ANTHROPIC_UPSTREAM, CLOUD_TS_OPENAI_UPSTREAM, CLOUD_TS_CHATGPT_UPSTREAM       upstream bases (tests, gateways)
//   CLOUD_TS_CHATGPT_VIA          route (default): a ChatGPT plan login is used here, like every other; machine: it is
//                                 sent to the thread's machine, whose agent holds it in memory and calls the plan's
//                                 backend itself. For a control plane that backend does not answer (a hosted one).

const PREFIX = "/v1/model";
const FAMILIES: ModelFamily[] = ["anthropic", "openai"];
const DEFAULT_TTL_MS = 60 * 60_000;

type Api = { family: ModelFamily; method: "GET" | "POST"; path: string; api: string; metered: boolean };
/** `path` is what the harness appends after its base URL's `/v1`. */
const APIS: Api[] = [
  { family: "anthropic", method: "POST", path: "/messages", api: "messages", metered: true },
  { family: "anthropic", method: "POST", path: "/messages/count_tokens", api: "count_tokens", metered: false },
  { family: "anthropic", method: "GET", path: "/models", api: "models", metered: false },
  { family: "openai", method: "POST", path: "/responses", api: "responses", metered: true },
  { family: "openai", method: "POST", path: "/responses/compact", api: "responses.compact", metered: true },
  { family: "openai", method: "POST", path: "/chat/completions", api: "chat.completions", metered: true },
  { family: "openai", method: "GET", path: "/models", api: "models", metered: false },
];

/** Said when the provider refused the person's own login on a model call. */
const REFUSED: Record<ModelFamily, string> = {
  anthropic: "Anthropic refused the login this chat runs on (a Claude sign-in or an API key). Connect it again in Settings > Cloud, then send again.",
  openai: "OpenAI refused the login this chat runs on (an API key or a ChatGPT sign-in). Connect it again in Settings > Cloud, then send again.",
};
const familyOf = (agent: AgentKind): ModelFamily | null => (agent === "claude" ? "anthropic" : agent === "codex" ? "openai" : null);
const hashOf = (token: string) => createHash("sha256").update(token).digest("hex");

type TokenRow = { machine_id: string; expires_at: number };
type OwnCreds = { creds: Partial<Record<ModelFamily, Credential>>; expiresAt: number | null; usedAt: number };
type UsageRecord = {
  machine: MachineInfo;
  thread: ThreadInfo | null;
  api: Api;
  credential: "platform" | "own";
  status: number;
  outcome: ModelUsageRow["outcome"];
  usage: Usage | null;
  ttfbMs: number | null;
  durationMs: number;
};

export type ModelRouteFeature = Feature & {
  /** A new route token for a machine (also what `machineEnv` hands out). The only time the token exists in the clear here. */
  mint(machineId: string): string;
  /** Replace a machine's tokens: new values go to the machine for later harness starts; old ones stop after `graceMs`. */
  rotate(machineId: string, graceMs?: number): { pushed: boolean };
  revoke(machineId: string): void;
  /** Keep or replace a thread's own credential (memory only). */
  setCredentials(threadId: string, c: ModelCredentials): ModelFamily[];
  clearCredentials(threadId: string): void;
};

export function modelRoute(): ModelRouteFeature {
  let ctx!: FeatureCtx;
  let platform: Partial<Record<ModelFamily, Credential>> = {};
  let ttlMs = DEFAULT_TTL_MS;
  let sweeper: (() => void) | null = null;
  const own = new Map<string, OwnCreds>(); // threadId -> the person's own credential, memory only
  // Where the deployment sets a sealing key, also kept encrypted (seal.ts): a runtime that drops memory when
  // idle (edge) would otherwise lose a login seconds after it was sent.
  let ownStore: Sealed<OwnCreds> | null = null;
  const pinned = new Set<string>(); // `${threadId}:${family}` that must use an own credential (mirrors the table)
  const active = new Map<string, string>(); // machineId -> thread that prompted last
  const renewedAt = new Map<string, number>(); // machineId -> last lease renewal
  const resumeTokens = new Map<string, string>(); // machineId -> the token a resumed session is given (memory only)
  const loginWaiters = new Map<string, Set<() => void>>(); // threadId -> model calls waiting for its login
  const askedAt = new Map<string, number>(); // threadId -> when its login was last asked for on the thread
  const failedAt = new Map<string, number>(); // threadId -> when a turn of it was last ended for want of a login

  const mode = () => ctx.env.CLOUD_TS_MODEL_ROUTE ?? "auto";
  /** Families whose route env every machine gets at boot. */
  const routed = (): ModelFamily[] => (mode() === "off" ? [] : mode() === "on" ? FAMILIES : FAMILIES.filter((f) => platform[f]));
  const baseUrl = () => {
    const e = ctx.env;
    if (e.CLOUD_TS_MODEL_ROUTE_URL) return e.CLOUD_TS_MODEL_ROUTE_URL.replace(/\/+$/, "");
    if (e.CLOUD_TS_PUBLIC_WS) return new URL(e.CLOUD_TS_PUBLIC_WS.replace(/^ws/, "http")).origin;
    if (e.CLOUD_TS_PUBLIC_URL) return e.CLOUD_TS_PUBLIC_URL.replace(/\/+$/, "");
    return `http://127.0.0.1:${e.PORT ?? 4780}`;
  };
  const routeEnv = (token: string, families: ModelFamily[]) => {
    const env: Record<string, string> = {};
    if (families.includes("anthropic")) Object.assign(env, { ANTHROPIC_BASE_URL: `${baseUrl()}${PREFIX}/anthropic`, ANTHROPIC_AUTH_TOKEN: token });
    if (families.includes("openai")) Object.assign(env, { OPENAI_BASE_URL: `${baseUrl()}${PREFIX}/openai/v1`, OPENAI_API_KEY: token });
    return env;
  };

  /** The route for one thread's session on the person's own login: the route's values and the thread's name. */
  const ownEnv = (token: string, family: ModelFamily, threadId: string) => {
    const env = routeEnv(token, [family]);
    if (family === "anthropic") env.ANTHROPIC_CUSTOM_HEADERS = `${MODEL_ROUTE_THREAD_HEADER}: ${threadId}`;
    // Codex sends headers from env names (its provider's `env_http_headers`): the machine's agent names this one.
    else env[MODEL_ROUTE_THREAD_ENV] = threadId;
    return env;
  };

  // ---------- a login used from the machine itself ----------

  /** The credential of `threadId` that goes to its machine instead of staying behind the route, when there is one. */
  const directOf = (threadId: string, family: ModelFamily): Extract<Credential, { kind: "plan" }> | null => {
    if (ctx.env.CLOUD_TS_CHATGPT_VIA !== "machine" || family !== "openai" || !pinned.has(`${threadId}:${family}`)) return null;
    const c = own.get(threadId)?.creds[family];
    return c?.kind === "plan" ? c : null;
  };
  /** Whether the thread's calls are the machine's own: also true while its login is not held (it was, and is asked for). */
  const direct = new Set<string>(); // threadIds (mirrors the table): its session's env stays the relay's when the login is not held
  const markDirect = (threadId: string) => {
    if (direct.has(threadId)) return;
    direct.add(threadId);
    ctx.sql.run("INSERT OR IGNORE INTO model_route_direct (thread_id) VALUES (?)", threadId);
  };
  const unmarkDirect = (threadId: string) => {
    if (!direct.delete(threadId)) return false;
    ctx.sql.run("DELETE FROM model_route_direct WHERE thread_id = ?", threadId);
    return true;
  };
  const directEnv = (threadId: string) => ({ [MODEL_DIRECT_ENV]: "openai", [MODEL_ROUTE_THREAD_ENV]: threadId });
  /** Sends the thread's login to its machine's agent (memory there). False when the machine is not connected. */
  const pushDirect = (threadId: string, machineId: string): boolean => {
    const c = directOf(threadId, "openai");
    const o = own.get(threadId);
    if (!c || !o) return false;
    const body: MachineDirectLogin = {
      threadId,
      family: "openai",
      upstream: upstreamUrl(ctx.env, c, "", ""),
      headers: { authorization: `Bearer ${c.secret}`, ...(c.accountId ? { "chatgpt-account-id": c.accountId } : {}) },
      ...(o.expiresAt !== null ? { expiresAt: o.expiresAt } : {}),
    };
    o.usedAt = Date.now();
    return ctx.sendToMachine(machineId, { op: "ext", ns: MODEL_ROUTE_NS, type: "direct", body });
  };

  // ---------- route tokens: stored only as hashes, leased, bound to one machine ----------

  const mint = (machineId: string) => {
    // The harness presents this with no team named: the suffix says which control plane issued it (routing only).
    const token = `cmr_${randomBytes(32).toString("base64url")}${ctx.routeTag()}`;
    const now = Date.now();
    ctx.sql.run("DELETE FROM model_route_tokens WHERE machine_id = ? AND expires_at < ?", machineId, now);
    ctx.sql.run("INSERT INTO model_route_tokens (hash, machine_id, created_at, expires_at) VALUES (?, ?, ?, ?)", hashOf(token), machineId, now, now + ttlMs);
    return token;
  };
  /** Extend a machine's leases. Called only on control-plane evidence of use (boot, thread start, thread events), never by a route request. */
  const renew = (machineId: string, force = false) => {
    const now = Date.now();
    if (!force && now - (renewedAt.get(machineId) ?? 0) < ttlMs / 4) return;
    renewedAt.set(machineId, now);
    ctx.sql.run("UPDATE model_route_tokens SET expires_at = ? WHERE machine_id = ? AND rotated_at IS NULL", now + ttlMs, machineId);
  };
  const revoke = (machineId: string) => {
    ctx.sql.run("DELETE FROM model_route_tokens WHERE machine_id = ?", machineId);
    renewedAt.delete(machineId);
    resumeTokens.delete(machineId);
    active.delete(machineId);
  };
  const rotate = (machineId: string, graceMs = 0) => {
    const now = Date.now();
    resumeTokens.delete(machineId);
    if (graceMs > 0)
      ctx.sql.run(
        "UPDATE model_route_tokens SET rotated_at = ?, expires_at = MIN(expires_at, ?) WHERE machine_id = ? AND rotated_at IS NULL",
        now,
        now + graceMs,
        machineId,
      );
    else ctx.sql.run("DELETE FROM model_route_tokens WHERE machine_id = ?", machineId);
    const families = routed();
    if (!families.length) return { pushed: false };
    const body: MachineEnvUpdate = { set: routeEnv(mint(machineId), families) };
    return { pushed: ctx.sendToMachine(machineId, { op: "ext", ns: MODEL_ROUTE_NS, type: "env", body }) };
  };
  /** The live machine a presented token belongs to, or why not. A deleted machine's tokens are dropped here. */
  const check = (req: Request): MachineInfo | "missing" | "invalid" | "expired" => {
    const auth = req.headers.get("authorization");
    const token = auth?.startsWith("Bearer ") ? auth.slice(7) : req.headers.get("x-api-key");
    if (!token) return "missing";
    const row = ctx.sql.get<TokenRow>("SELECT machine_id, expires_at FROM model_route_tokens WHERE hash = ?", hashOf(token));
    if (!row) return "invalid";
    const machine = ctx.control.getMachine(row.machine_id);
    if (!machine || machine.state === "deleted") {
      revoke(row.machine_id);
      return "invalid";
    }
    return row.expires_at < Date.now() ? "expired" : machine;
  };
  const sweep = () => {
    const now = Date.now();
    for (const r of ctx.sql.all<{ machine_id: string }>("SELECT DISTINCT machine_id FROM model_route_tokens")) {
      const m = ctx.control.getMachine(r.machine_id);
      if (!m || m.state === "deleted") revoke(r.machine_id);
    }
    ctx.sql.run("DELETE FROM model_route_tokens WHERE expires_at < ?", now - 24 * 3600_000);
    for (const id of [...direct]) if (!ctx.control.getThread(id)) unmarkDirect(id);
    for (const [id, c] of own)
      if (!ctx.control.getThread(id) || now - c.usedAt > 7 * 24 * 3600_000) {
        own.delete(id);
        ownStore?.del(id);
      }
  };

  // ---------- credentials ----------

  const setCredentials = (threadId: string, c: ModelCredentials) => {
    const creds = ownCredentials(c?.env);
    const families = Object.keys(creds) as ModelFamily[];
    if (!families.length) throw new Error("no usable credential in credentials.env");
    const kept: OwnCreds = { creds: { ...own.get(threadId)?.creds, ...creds }, expiresAt: typeof c.expiresAt === "number" ? c.expiresAt : null, usedAt: Date.now() };
    own.set(threadId, kept);
    ownStore?.put(threadId, kept);
    askedAt.delete(threadId);
    failedAt.delete(threadId);
    for (const go of loginWaiters.get(threadId) ?? []) go();
    for (const f of families) {
      pinned.add(`${threadId}:${f}`);
      ctx.sql.run("INSERT OR IGNORE INTO model_route_own (thread_id, family) VALUES (?, ?)", threadId, f);
    }
    // A fresh login for a thread whose calls are its machine's own goes there at once: a running harness uses it.
    const machineId = ctx.control.getThread(threadId)?.machineId;
    if (directOf(threadId, "openai")) {
      markDirect(threadId);
      if (machineId) pushDirect(threadId, machineId);
    }
    return families;
  };
  const clearCredentials = (threadId: string) => {
    own.delete(threadId);
    ownStore?.del(threadId);
    const machineId = ctx.control.getThread(threadId)?.machineId;
    if (unmarkDirect(threadId) && machineId) {
      const body: MachineDirectClear = { threadId };
      ctx.sendToMachine(machineId, { op: "ext", ns: MODEL_ROUTE_NS, type: "direct.clear", body });
    }
    for (const f of FAMILIES) pinned.delete(`${threadId}:${f}`);
    ctx.sql.run("DELETE FROM model_route_own WHERE thread_id = ?", threadId);
  };
  /**
   * A thread started on the person's own login only ever uses that login: when it is missing
   * (control plane restarted) or expired, the request fails with a clear error instead of
   * quietly billing the platform's key.
   */
  const resolve = (
    family: ModelFamily,
    thread: ThreadInfo | null,
  ): { cred: Credential; source: "platform" | "own" } | { error: string; need?: ModelLoginNeeded["reason"] } => {
    if (thread && pinned.has(`${thread.id}:${family}`)) {
      const o = own.get(thread.id);
      const cred = o?.creds[family];
      if (!o || !cred) return { error: "This chat runs on your own model login, and the control plane no longer holds it. Send it again to continue.", need: "missing" };
      if (o.expiresAt !== null && o.expiresAt < Date.now()) return { error: "Your model login for this chat has expired. Send a fresh one to continue.", need: "expired" };
      o.usedAt = Date.now();
      return { cred, source: "own" };
    }
    const cred = platform[family];
    return cred ? { cred, source: "platform" } : { error: "No model credential is set up for this chat." };
  };

  const loginWaitMs = () => {
    const n = Number(ctx.env.CLOUD_TS_MODEL_LOGIN_WAIT_MS);
    return ctx.env.CLOUD_TS_MODEL_LOGIN_WAIT_MS !== undefined && Number.isFinite(n) && n >= 0 ? n : 20_000;
  };
  /** Says on the thread that its login is needed (at most every few seconds), for a client that holds it to send. */
  const askLogin = (thread: ThreadInfo, family: ModelFamily, reason: ModelLoginNeeded["reason"]) => {
    const now = Date.now();
    if (now - (askedAt.get(thread.id) ?? 0) < 5000) return;
    askedAt.set(thread.id, now);
    const data: ModelLoginNeeded = { state: "needed", family, reason };
    ctx.control.append(thread.id, { t: "raw", kind: MODEL_LOGIN_EVENT, data });
  };
  /**
   * The thread's login is not held: ask for it on the thread and wait for it. Resolves true when one arrived.
   * Every call of the thread waits on the same ask; a call the agent gave up on stops waiting.
   */
  const awaitLogin = (thread: ThreadInfo, family: ModelFamily, reason: ModelLoginNeeded["reason"], signal: AbortSignal): Promise<boolean> => {
    const ms = loginWaitMs();
    // A turn of this thread was just ended for want of the login: its later calls are not held again.
    if (!ms || Date.now() - (failedAt.get(thread.id) ?? 0) < 60_000) return Promise.resolve(false);
    askLogin(thread, family, reason);
    return new Promise<boolean>((res) => {
      let set = loginWaiters.get(thread.id);
      if (!set) loginWaiters.set(thread.id, (set = new Set()));
      const end = (got: boolean) => {
        clearTimeout(timer);
        signal.removeEventListener("abort", lost);
        set!.delete(go);
        if (!set!.size) loginWaiters.delete(thread.id);
        res(got);
      };
      const go = () => end(true);
      const lost = () => end(false);
      const timer = setTimeout(lost, ms);
      signal.addEventListener("abort", lost);
      set.add(go);
    });
  };
  /**
   * No login came (or the provider refused the one held): the turn ends with the reason and a code a client acts
   * on, instead of the agent sitting at its own sign-in until someone gives up on it. Once per turn.
   */
  const failLogin = (thread: ThreadInfo, family: ModelFamily, reason: ModelLoginNeeded["reason"], message: string) => {
    const now = Date.now();
    if (now - (failedAt.get(thread.id) ?? 0) < 60_000) return;
    failedAt.set(thread.id, now);
    ctx.control.append(thread.id, { t: "error", message, code: MODEL_LOGIN_NEEDED_CODE, details: { family, reason } });
    ctx.control.cancel(thread.id);
  };

  /**
   * Open (or keep open) the connection to the upstream this thread will use, so its first model
   * call does not pay for DNS and the TLS handshake. One bare HEAD to the origin, with no
   * credential, at most every 20 s per origin; the connection stays in the fetch pool.
   */
  const warmedAt = new Map<string, number>();
  const warm = (family: ModelFamily, thread: ThreadInfo) => {
    const r = resolve(family, thread);
    if ("error" in r) return;
    const origin = new URL(upstreamUrl(ctx.env, r.cred, "", "")).origin;
    const now = Date.now();
    if (now - (warmedAt.get(origin) ?? 0) < 20_000) return;
    warmedAt.set(origin, now);
    fetch(origin, { method: "HEAD", redirect: "manual" }).then(
      (res) => void res.body?.cancel(),
      () => {},
    );
  };

  /** The thread a request is for: named by header, else the one that prompted last on the machine. */
  const attribute = (req: Request, machineId: string): ThreadInfo | null => {
    const named = req.headers.get(MODEL_ROUTE_THREAD_HEADER);
    const t = named ? ctx.control.getThread(named) : undefined;
    if (t?.machineId === machineId) return t;
    const a = active.get(machineId);
    const at = a ? ctx.control.getThread(a) : undefined;
    if (at?.machineId === machineId) return at;
    const latest = ctx.control.listThreads().find((x) => x.machineId === machineId) ?? null; // newest first
    if (latest) active.set(machineId, latest.id);
    return latest;
  };

  // ---------- usage ----------

  const record = (r: UsageRecord) => {
    const u = r.usage;
    ctx.sql.run(
      `INSERT INTO model_route_usage (id, ts, thread_id, machine_id, user_id, team_id, family, api, model, credential, status, outcome,
         input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, ttfb_ms, duration_ms)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      newId("mu"),
      Date.now(),
      r.thread?.id ?? null,
      r.machine.id,
      r.thread?.createdBy ?? null,
      r.thread?.teamId ?? r.machine.teamId ?? null,
      r.api.family,
      r.api.api,
      u?.model ?? null,
      r.credential,
      r.status,
      r.outcome,
      u?.input ?? 0,
      u?.output ?? 0,
      u?.cacheRead ?? 0,
      u?.cacheWrite ?? 0,
      r.ttfbMs,
      r.durationMs,
    );
  };

  // ---------- the proxy ----------

  const proxy =
    (api: Api): RouteHandler =>
    async (req, rc) => {
      const t0 = performance.now();
      const { family } = api;
      const machine = check(req);
      if (typeof machine === "string")
        return routeError(family, 401, "authentication_error", machine === "expired" ? "The model route token has expired." : "A valid model route token is required.");
      const thread = attribute(req, machine.id);
      let r = resolve(family, thread);
      // The person's own login is not here (this plane restarted, or it ran out): a client that holds it is asked
      // on the thread, and the call waits for it rather than failing the agent's turn.
      if ("error" in r && r.need && thread) {
        // Stay in memory while it waits (edge): the login arrives on another request.
        const waiting = awaitLogin(thread, family, r.need, req.signal);
        ctx.waitUntil(waiting);
        if (await waiting) r = resolve(family, thread);
        if ("error" in r) {
          if (!req.signal.aborted) failLogin(thread, family, r.need ?? "missing", r.error);
          return routeError(family, 401, "authentication_error", r.error);
        }
      }
      if ("error" in r) return routeError(family, 401, "authentication_error", r.error);
      const { cred, source } = r;
      // A model call can be silent for longer than the server's idle timeout (thinking, a long tool-free answer).
      rc.setIdleTimeout?.(0);

      // The request body is read whole and sent with its length (some upstreams refuse a chunked
      // request). Nothing can answer before the last request byte anyway; the response is what streams.
      const body = req.method === "GET" ? undefined : await req.arrayBuffer().catch(() => null);
      if (body === null) return routeError(family, 400, "invalid_request_error", "The request body could not be read.");
      const abort = new AbortController();
      const onAbort = () => abort.abort();
      req.signal.addEventListener("abort", onAbort);
      const done = (status: number, outcome: UsageRecord["outcome"], usage: Usage | null, ttfbMs: number | null) => {
        req.signal.removeEventListener("abort", onAbort);
        if (api.metered) record({ machine, thread, api, credential: source, status, outcome, usage, ttfbMs, durationMs: performance.now() - t0 });
      };

      let up: Response;
      try {
        up = await fetch(upstreamUrl(ctx.env, cred, api.path, rc.url.search), {
          method: req.method,
          headers: upstreamHeaders(req.headers, cred),
          body,
          signal: abort.signal,
          redirect: "manual",
        });
      } catch {
        // The error is not passed on or logged: it can carry request details.
        const cancelled = req.signal.aborted;
        done(0, cancelled ? "cancelled" : "error", null, null);
        return routeError(family, cancelled ? 499 : 502, "api_error", "The model route could not reach the model provider.");
      }
      const ttfbMs = performance.now() - t0;
      const headers = downstreamHeaders(up.headers);
      // The provider refused the person's own login: said on the thread, so a client can send a fresh one.
      if (up.status === 401 && source === "own" && thread) {
        askLogin(thread, family, "rejected");
        // A model call (not a listing some logins may not make): the turn ends saying whose login was refused,
        // with the code a client shows its sign-in for, in place of the agent's own "authentication required".
        if (api.metered) failLogin(thread, family, "rejected", REFUSED[family]);
      }
      if (!up.body || !api.metered) {
        done(up.status, up.ok ? "ok" : "error", null, ttfbMs);
        return new Response(up.body, { status: up.status, headers });
      }

      // Pass-through with a pull per chunk: a chunk is read from upstream only when the client
      // side asks for one (backpressure, nothing queued here), handed on first and counted after.
      const meter = new UsageMeter(family, (up.headers.get("content-type") ?? "").includes("text/event-stream"));
      const reader = up.body.getReader();
      let finished = false;
      const finish = (outcome: UsageRecord["outcome"]) => {
        if (finished) return;
        finished = true;
        done(up.status, outcome, meter.end(), ttfbMs);
      };
      const stream = new ReadableStream<Uint8Array>(
        {
          async pull(c) {
            try {
              const { value, done: end } = await reader.read();
              if (end) {
                c.close();
                finish(up.ok ? "ok" : "error");
                return;
              }
              c.enqueue(value);
              meter.push(value);
            } catch (e) {
              finish(req.signal.aborted ? "cancelled" : "error");
              c.error(e);
            }
          },
          cancel() {
            // The client went away: stop the upstream generation too.
            finish("cancelled");
            abort.abort();
          },
        },
        { highWaterMark: 0 },
      );
      return new Response(stream, { status: up.status, headers });
    };

  // ---------- management routes ----------

  const json = (v: unknown, status = 200) => Response.json(v, { status });
  const threadFor = (id: string, p: Principal | null) => {
    const t = ctx.control.getThread(id);
    if (!t || !visibleTo(p, t.teamId)) return null;
    // A person's login is theirs: only the thread's starter (or the local admin of a thread without one) sets it.
    return !p || !t.createdBy || t.createdBy === p.userId ? t : null;
  };

  const usageQuery = (url: URL, p: Principal | null): ModelUsageResponse => {
    const q = url.searchParams;
    const where: string[] = [];
    const args: SqlValue[] = [];
    const add = (sql: string, v: SqlValue) => {
      where.push(sql);
      args.push(v);
    };
    if (p) add("(team_id = ? OR team_id IS NULL)", p.teamId);
    if (p && p.role !== "admin") add("user_id = ?", p.userId);
    if (q.get("threadId")) add("thread_id = ?", q.get("threadId"));
    if (q.get("userId")) add("user_id = ?", q.get("userId"));
    if (q.get("machineId")) add("machine_id = ?", q.get("machineId"));
    if (q.get("since")) add("ts >= ?", Number(q.get("since")));
    if (q.get("until")) add("ts < ?", Number(q.get("until")));
    const w = where.length ? `WHERE ${where.join(" AND ")}` : "";
    const sums = `COUNT(*) AS requests, COALESCE(SUM(input_tokens), 0) AS inputTokens, COALESCE(SUM(output_tokens), 0) AS outputTokens,
      COALESCE(SUM(cache_read_tokens), 0) AS cacheReadTokens, COALESCE(SUM(cache_write_tokens), 0) AS cacheWriteTokens`;
    const totals = ctx.sql.get<ModelUsageTotals>(`SELECT ${sums} FROM model_route_usage ${w}`, ...args)!;
    const keys: Record<ModelUsageGroupBy, string> = {
      thread: "thread_id",
      user: "user_id",
      model: "model",
      machine: "machine_id",
      day: "strftime('%Y-%m-%d', ts / 1000, 'unixepoch')",
    };
    const key = keys[(q.get("groupBy") ?? "thread") as ModelUsageGroupBy] ?? keys.thread;
    const groups = ctx.sql.all<ModelUsageGroup>(`SELECT ${key} AS key, ${sums} FROM model_route_usage ${w} GROUP BY 1 ORDER BY MAX(ts) DESC LIMIT 500`, ...args);
    const out: ModelUsageResponse = { totals, groups };
    const n = Math.min(Number(q.get("rows") ?? 0) || 0, 1000);
    if (n > 0)
      out.rows = ctx.sql.all<ModelUsageRow>(
        `SELECT id, ts, thread_id AS threadId, machine_id AS machineId, user_id AS userId, team_id AS teamId, family, api, model, credential, status, outcome,
           input_tokens AS inputTokens, output_tokens AS outputTokens, cache_read_tokens AS cacheReadTokens, cache_write_tokens AS cacheWriteTokens,
           ttfb_ms AS ttfbMs, duration_ms AS durationMs
         FROM model_route_usage ${w} ORDER BY ts DESC, rowid DESC LIMIT ?`,
        ...args,
        n,
      );
    return out;
  };

  return {
    name: "model-route",
    mint,
    rotate,
    revoke,
    setCredentials,
    clearCredentials,

    init(c) {
      ctx = c;
      platform = platformCredentials(c.env);
      ttlMs = Number(c.env.CLOUD_TS_MODEL_ROUTE_TTL_MS) || DEFAULT_TTL_MS;
      c.sql.exec(`
        CREATE TABLE IF NOT EXISTS model_route_tokens (hash TEXT PRIMARY KEY, machine_id TEXT NOT NULL, created_at INTEGER NOT NULL,
          expires_at INTEGER NOT NULL, rotated_at INTEGER);
        CREATE INDEX IF NOT EXISTS model_route_tokens_machine ON model_route_tokens (machine_id);
        CREATE TABLE IF NOT EXISTS model_route_own (thread_id TEXT NOT NULL, family TEXT NOT NULL, PRIMARY KEY (thread_id, family)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS model_route_direct (thread_id TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS model_route_usage (id TEXT PRIMARY KEY, ts INTEGER NOT NULL, thread_id TEXT, machine_id TEXT NOT NULL,
          user_id TEXT, team_id TEXT, family TEXT NOT NULL, api TEXT NOT NULL, model TEXT, credential TEXT NOT NULL, status INTEGER NOT NULL,
          outcome TEXT NOT NULL, input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL, cache_read_tokens INTEGER NOT NULL,
          cache_write_tokens INTEGER NOT NULL, ttfb_ms REAL, duration_ms REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS model_route_usage_thread ON model_route_usage (thread_id, ts);
        CREATE INDEX IF NOT EXISTS model_route_usage_team ON model_route_usage (team_id, ts);
      `);
      for (const r of c.sql.all<{ thread_id: string; family: string }>("SELECT thread_id, family FROM model_route_own")) pinned.add(`${r.thread_id}:${r.family}`);
      for (const r of c.sql.all<{ thread_id: string }>("SELECT thread_id FROM model_route_direct")) direct.add(r.thread_id);
      sweeper?.();
      const store = (ownStore = sealed(c, "model-route.own"));
      // Only while there is something to clear: an idle team arms no wake-up for this.
      sweeper = c.timers.every(60_000, sweep, {
        when: () => own.size > 0 || !!c.sql.get("SELECT 1 AS x FROM model_route_tokens WHERE expires_at < ? LIMIT 1", Date.now() - 24 * 3600_000),
      });
      // Nothing to wait for without a sealing key: init stays synchronous then.
      if (!store.on) return;
      return store.load().then((m) => {
        for (const [k, v] of m) if (!own.has(k)) own.set(k, v);
      });
    },

    shutdown() {
      sweeper?.();
      sweeper = null;
      own.clear();
    },

    machineEnv(machine) {
      const families = routed();
      if (!families.length) return {};
      renew(machine.id, true); // a resumed machine's harnesses still hold their earlier token
      return routeEnv(mint(machine.id), families);
    },

    async beforeSessionStart({ thread, machine, req }) {
      const family = familyOf(thread.agent);
      const credentials = (req as CreateThreadModelFields).credentials;
      if (credentials) setCredentials(thread.id, credentials); // throws on a bad one: the thread shows the error
      active.set(machine.id, thread.id);
      renew(machine.id, true);
      if (!family) return;
      // A login the provider takes only from the machine: the machine's agent holds it, and the session is its relay's.
      if (directOf(thread.id, family)) {
        markDirect(thread.id);
        pushDirect(thread.id, machine.id);
        return { env: directEnv(thread.id) };
      }
      // Open the upstream connection now, so the first model call does not pay for the handshake.
      if (mode() !== "off") warm(family, thread);
      // Own login on a machine that was not booted with the route for this family: this session gets it.
      if (mode() === "off" || routed().includes(family) || !pinned.has(`${thread.id}:${family}`)) return;
      return { env: ownEnv(mint(machine.id), family, thread.id) };
    },

    // Own login on a machine not booted with the route: a session the machine lost needs the route again. One
    // token per machine for this control plane's life, so a prompt mints nothing.
    sessionEnv(thread) {
      const family = familyOf(thread.agent);
      if (family === "openai" && direct.has(thread.id)) return directEnv(thread.id);
      if (!family || !thread.machineId || mode() === "off" || routed().includes(family) || !pinned.has(`${thread.id}:${family}`)) return undefined;
      let token = resumeTokens.get(thread.machineId);
      if (!token) resumeTokens.set(thread.machineId, (token = mint(thread.machineId)));
      return ownEnv(token, family, thread.id);
    },

    onThreadEvent(thread, e) {
      if (!thread.machineId) return;
      if (e.ev.t === "user") active.set(thread.machineId, thread.id);
      renew(thread.machineId);
    },

    // A direct call on a machine has no usable login: one held here is sent again (the machine's agent restarted);
    // otherwise the thread's client is asked, as for a call through the route, and the turn ends when none comes.
    onMachineExt(machineId, msg: Ext) {
      if (msg.ns !== MODEL_ROUTE_NS || msg.type !== "direct.needed") return;
      const b = (msg.body ?? {}) as MachineDirectNeeded;
      const thread = typeof b.threadId === "string" ? ctx.control.getThread(b.threadId) : undefined;
      if (!thread || thread.machineId !== machineId || !direct.has(thread.id)) return;
      const r = resolve("openai", thread);
      if (b.reason === "rejected") {
        askLogin(thread, "openai", "rejected");
        failLogin(thread, "openai", "rejected", "ChatGPT refused the sign-in this chat runs on. Sign in to ChatGPT again in Settings > Cloud, then send again.");
        return;
      }
      if (!("error" in r)) return void pushDirect(thread.id, machineId);
      const need = r.need ?? "missing";
      const waiting = awaitLogin(thread, "openai", need, new AbortController().signal).then((got) => {
        // A login that came was sent to the machine by `setCredentials`.
        if (!got) failLogin(thread, "openai", need, r.error);
      });
      ctx.waitUntil(waiting);
    },

    onClientExt(client, msg: Ext) {
      if (msg.ns !== MODEL_ROUTE_NS || msg.type !== "credentials.update") return;
      const b = (msg.body ?? {}) as CredentialsUpdate;
      let body: CredentialsUpdateResult;
      try {
        if (!threadFor(String(b.threadId), client.principal)) throw new Error("no such thread");
        body = { ok: true, families: setCredentials(b.threadId, b) };
      } catch (e) {
        body = { error: (e as Error).message };
      }
      if (msg.id) client.send({ op: "ext", ns: MODEL_ROUTE_NS, type: "credentials.update.result", id: msg.id, body });
    },

    routes() {
      const routes: Routes = {
        "GET /v1/model-route/status": () =>
          json({
            mode: mode(),
            ttlMs,
            families: Object.fromEntries(FAMILIES.map((f) => [f, { routed: routed().includes(f), platform: !!platform[f] }])),
          }),
        "GET /v1/model-route/usage": (_req, rc) => json(usageQuery(rc.url, rc.principal)),
        "POST /v1/model-route/machines/:id/rotate": async (req, rc) => {
          const m = ctx.control.getMachine(req.params.id!);
          if (!m || !visibleTo(rc.principal, m.teamId)) return json({ error: "not found" }, 404);
          const b = (await req.json().catch(() => ({}))) as { graceMs?: number };
          return json({ ok: true, ...rotate(m.id, Math.max(0, Number(b.graceMs) || 0)) });
        },
        "PUT /v1/model-route/threads/:id/credentials": async (req, rc) => {
          const t = threadFor(req.params.id!, rc.principal);
          if (!t) return json({ error: "not found" }, 404);
          // A parse error can quote the body, so it is not echoed.
          const b = (await req.json().catch(() => null)) as ModelCredentials | null;
          if (!b) return json({ error: "invalid JSON" }, 400);
          try {
            return json({ ok: true, families: setCredentials(t.id, b) });
          } catch (e) {
            return json({ error: (e as Error).message }, 400);
          }
        },
        "DELETE /v1/model-route/threads/:id/credentials": (req, rc) => {
          const t = threadFor(req.params.id!, rc.principal);
          if (!t) return json({ error: "not found" }, 404);
          clearCredentials(t.id);
          return json({ ok: true });
        },
      };
      // Public to the built-in auth: these authenticate with the machine's route token, not an API principal.
      for (const api of APIS) routes[`${api.method} ${PREFIX}/${api.family}/v1${api.path}`] = { public: true, handler: proxy(api) };
      return routes;
    },
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const modelRouteFeature = perControl(modelRoute);

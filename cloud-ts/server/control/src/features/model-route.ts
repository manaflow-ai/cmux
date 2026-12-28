import { createHash, randomBytes } from "node:crypto";
import type { AgentKind, Ext, MachineInfo, Principal, ThreadInfo } from "@cloud-ts/protocol";
import { NEW_INFERENCE_CHAT, newId } from "@cloud-ts/protocol";
import type {
  AccountTokenResult,
  AccountTokenUpdate,
  CreateThreadModelFields,
  CredentialsUpdate,
  CredentialsUpdateResult,
  IncludedModels,
  MachineDirectClear,
  MachineDirectLogin,
  MachineDirectNeeded,
  MachineEnvUpdate,
  ModelCredentials,
  ModelFamily,
  ModelUsageGroup,
  ModelUsageGroupBy,
  ModelUsageResponse,
  ModelUsageRow,
  ModelUsageTotals,
  ModelLoginNeeded,
} from "@cloud-ts/protocol/ext/model-route";
import {
  MODEL_ROUTE_ACCOUNT_TOKEN,
  MODEL_ROUTE_NS,
  MODEL_ROUTE_EFFORT_HEADER,
  MODEL_ROUTE_INFERENCE_HEADER,
  MODEL_ROUTE_THREAD_HEADER,
  MODEL_LOGIN_EVENT,
  MODEL_LOGIN_NEEDED_CODE,
} from "@cloud-ts/protocol/ext/model-route";
import { MODEL_ROUTE_ACCOUNT_HEADER } from "@cloud-ts/protocol/ext/model-route";
import type { InferenceRetention, InferenceRetentionChange, InferenceStatus } from "@cloud-ts/protocol/ext/model-route";
import { OTHER_PLAN_UPGRADE_TO, PLAN_PRICING } from "@cloud-ts/protocol/ext/pricing";
import type { AccountUsage, CreditBalance, CreditPack, LimitDetails, PricedPlanId, UsageBar } from "@cloud-ts/protocol/ext/pricing";
import { CREDIT_KINDS, CREDIT_PACKS, PRICING_VERSION, packCredits } from "@cloud-ts/protocol/ext/pricing";
import { INFERENCE_CONSENT_CODE, INFERENCE_SPEND_CAP_CODE, INFERENCE_UNAVAILABLE_CODE } from "@cloud-ts/protocol/ext/model-route";
import type { PlanResponse } from "@cloud-ts/protocol/ext/plan";
import { type TierRefusal, tierRefusal } from "./model-route/tiers.ts";

import { includedOffers, routerDefault } from "./model-route/offers.ts";

/** The cmux model router's `GET /v1/inference/credits`. */
type RouterCredits = {
  enabled: boolean;
  can_grant: boolean;
  can_buy?: boolean;
  balance?: CreditBalance;
  /** The machine minutes balance, where the router keeps it apart from model usage. */
  machine_minutes?: { minutes?: number; can_buy?: boolean; expires_at?: number | null };
  /** The packs the router sells, of either kind; absent on a router with one balance. */
  packs?: { id?: unknown; kind?: unknown; price_usd?: unknown; credits?: unknown; minutes?: unknown }[];
};

const isCreditKind = (value: unknown) => CREDIT_KINDS.some((kind) => kind === value);

/** The packs a billing page offers: the router's own list where it says one (two kinds), else the one balance's. */
export function packsOffered(credits: RouterCredits | null | undefined): CreditPack[] {
  if (!credits?.enabled) return [];
  if (!Array.isArray(credits.packs)) return CREDIT_PACKS.map((p) => ({ ...p, grants: packCredits(p), inference_credits: packCredits(p) }));
  return credits.packs.flatMap((p) => {
    if (typeof p.id !== "string" || typeof p.price_usd !== "number" || typeof p.credits !== "number" || (p.kind !== undefined && !isCreditKind(p.kind))) return [];
    const minutes = p.kind === "machine_minutes";
    if (minutes && typeof p.minutes !== "number") return [];
    // `credits` is the cents paid, as the one balance's packs say it; what the pack grants is `grants`.
    return [{ id: p.id, price_usd: p.price_usd, credits: Math.round(p.price_usd * 100), grants: p.credits, kind: minutes ? ("machine_minutes" as const) : ("inference" as const), ...(minutes ? { minutes: p.minutes as number } : { inference_credits: p.credits }) }];
  });
}
import { MODEL_DIRECT_ENV, MODEL_ROUTE_THREAD_ENV } from "@cloud-ts/protocol/ext/model-route";
import { visibleTo } from "../control.ts";
import { plansFor } from "./plans.ts";
import type { SqlValue } from "../sql.ts";
import { UsageMeter, type Usage } from "./model-route/meter.ts";
import {
  type Credential,
  downstreamHeaders,
  includedBody,
  includedFetch,
  includedVouch,
  includedVouches,
  includedInProcess,
  includedModel,
  includedUpstream,
  jwtExpiry,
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
// per-machine route token; the control plane swaps in the real credential (the person's own login
// passed at thread start, else the models their cmux plan includes, else the platform's key) and
// streams the answer straight back. No provider key or login is ever on the machine.
//
// Included models (Austin, 2026-12-05: inference is on by default for cmux NEXT Plus, Pro and Max):
// a Claude chat with no login of its own goes to the cmux platform's model router with the
// person's cmux account token (sent by the cmux bridge, `account.token`, memory only). The router
// admits the team by its plan, counts the plan's credits and answers 402 once they are used; this
// route only names the model the router's way (`includedModel`) and records the call `included`.
//
// Env (control plane):
//   CLOUD_TS_MODEL_ROUTE          auto (default): route a family when the platform has a credential for it; on: always; off
//   CLOUD_TS_MODEL_ROUTE_URL      public http(s) base of this control plane as machines reach it
//   CLOUD_TS_MODEL_ROUTE_TTL_MS   route token lease (default 1 h), renewed while the machine is in use
//   CLOUD_TS_MODEL_LOGIN_WAIT_MS  how long a model call of a thread on the person's own login waits for that login
//                                 to be sent again when it is not held (default 20 s; 0: no wait)
//   CLOUD_TS_ANTHROPIC_API_KEY | CLOUD_TS_ANTHROPIC_AUTH_TOKEN, CLOUD_TS_OPENAI_API_KEY    platform credentials
//   CLOUD_TS_ANTHROPIC_UPSTREAM, CLOUD_TS_OPENAI_UPSTREAM, CLOUD_TS_CHATGPT_UPSTREAM       upstream bases (tests, gateways)
//   CLOUD_TS_INCLUDED_UPSTREAM    the cmux platform's model router, https://<platform>/v1/inference (unset or off: none)
//   CLOUD_TS_INCLUDED_MODEL, CLOUD_TS_INCLUDED_OPUS_MODEL, CLOUD_TS_INCLUDED_FAST_MODEL     router ids for Claude's slots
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
/** A chat on the plan's included models whose person the router does not know (the bridge shows this code as Sign in). */
const SIGNED_OUT = "This chat runs on the models your cmux plan includes. Open cmux and sign in to continue.";
const SIGNED_OUT_CODE = "auth.required";
/** The router refused the account token held for the person, or none was held and no host vouched (or its word was refused). */
type SignedOutReason = "token_refused" | "no_vouch" | "vouch_refused";
const familyOf = (agent: AgentKind): ModelFamily | null => (agent === "claude" ? "anthropic" : agent === "codex" ? "openai" : null);
const hashOf = (token: string) => createHash("sha256").update(token).digest("hex");

type TokenRow = { machine_id: string; expires_at: number };
type OwnCreds = { creds: Partial<Record<ModelFamily, Credential>>; expiresAt: number | null; usedAt: number };
type AccountToken = { token: string; expiresAt: number };
type Source = "platform" | "own" | "included";
type UsageRecord = {
  machine: MachineInfo;
  thread: ThreadInfo | null;
  api: Api;
  credential: Source;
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

/** The longest a turn keeps its state in memory. */
const KEEP_MAX_MS = 24 * 3600_000;
/** How long a prompt counts as still to begin on a thread at rest. One taken into a running turn never begins its own. */
const WAITING_MAX_MS = 5 * 60_000;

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
  const accounts = new Map<string, AccountToken>(); // person (userId, "" for the local admin) -> cmux account token, memory only
  const resumeTokens = new Map<string, string>(); // machineId -> the token a resumed session is given (memory only)
  const loginWaiters = new Map<string, Set<() => void>>(); // threadId -> model calls waiting for its login
  const askedAt = new Map<string, number>(); // threadId -> when its login was last asked for on the thread
  const failedAt = new Map<string, number>(); // threadId -> when a turn of it was last ended for want of a login

  // ---------- a login through its turn ----------

  /** threadId -> the hold on this runtime's memory while a turn on the person's own login runs. */
  const kept = new Map<string, { since: number; release: () => void }>();
  /**
   * Keeps the turn's state in memory while a command runs, until the turn ends. Nothing is written. Not for a login
   * that is also sealed, or that the machine itself holds.
   */
  const keep = (threadId: string) => {
    if (kept.has(threadId) || ownStore?.on || direct.has(threadId) || !own.has(threadId)) return;
    let release!: () => void;
    ctx.waitUntil(new Promise<void>((done) => (release = done)));
    kept.set(threadId, { since: Date.now(), release });
  };
  /** threadId -> its prompts whose turn has not begun: on their way, queued, or behind a harness that comes up. */
  const waiting = new Map<string, { ids: Set<string>; at: number }>();
  const letGo = (threadId: string) => {
    kept.get(threadId)?.release();
    kept.delete(threadId);
  };
  /** Lets go of what no turn needs any more. */
  const letGoOfLeft = (now: number) => {
    const rests = (t: ThreadInfo) => t.status === "ready" || t.status === "idle";
    for (const [id, w] of waiting) {
      const t = ctx.control.getThread(id);
      if (!t || t.status === "error" || (rests(t) && now - w.at > WAITING_MAX_MS)) waiting.delete(id);
    }
    for (const [id, k] of kept) {
      const t = ctx.control.getThread(id);
      const m = t?.machineId ? ctx.control.getMachine(t.machineId) : undefined;
      const until = own.get(id)?.expiresAt ?? Infinity;
      // A start may be between two machines; a turn is not. A harness that is up with no prompt says no more than that.
      const starting = t?.status === "starting" && t.marks.session_ready === undefined;
      const placed = starting || (m && m.state !== "paused" && m.state !== "deleted");
      const done = t && !waiting.has(id) && (rests(t) || (t.status === "starting" && !starting));
      if (!t || t.status === "error" || !placed || done || until < now || now - k.since > KEEP_MAX_MS) letGo(id);
    }
  };

  const mode = () => ctx.env.CLOUD_TS_MODEL_ROUTE ?? "auto";
  const included = () => includedUpstream(ctx.env);
  /** Families whose route env every machine gets at boot: with included models, Claude always has a way. */
  const routed = (): ModelFamily[] =>
    mode() === "off" ? [] : mode() === "on" ? FAMILIES : FAMILIES.filter((f) => platform[f] || (f === "anthropic" && included()));
  const personOf = (userId: string | null | undefined) => userId ?? "";
  /** The person's cmux account token while it is good, else undefined. */
  const accountToken = (userId: string | null | undefined) => {
    const t = accounts.get(personOf(userId));
    if (t && t.expiresAt > Date.now()) return t.token;
    if (t) accounts.delete(personOf(userId));
    return undefined;
  };
  /** The machine a person's included call last came from: what the host vouches for when no account token is held. */
  const machineOf = new Map<string, string>(); // person -> machineId
  /** person -> the hash of their account token the router refused last, until another one comes (setAccountToken). */
  const refusedToken = new Map<string, string>();
  /**
   * The host's word for the machine's owner, for a call of `userId`. The word names the owner, whose plan pays. So a
   * person whose own sign-in the router refused gets it only on a machine of their own, whichever chat it was refused
   * in: on another person's machine that owner would pay for them. An owner that is not known is nobody's.
   */
  const wordFor = async (userId: string | null | undefined, machineId: string | undefined): Promise<string | undefined> => {
    if (!machineId) return undefined;
    if (refusedToken.has(personOf(userId))) {
      const owner = ctx.control.machineOwner(machineId)?.ownerId;
      if (!owner || owner !== userId) return undefined;
    }
    return includedVouch(machineId);
  };
  /** The router refused this account token (signed out, revoked): gone, and the person is marked until another comes. */
  const refuseAccountToken = (userId: string | null | undefined, token: string) => {
    if (accounts.get(personOf(userId))?.token !== token) return; // another one came meanwhile
    accounts.delete(personOf(userId));
    refusedToken.set(personOf(userId), hashOf(token));
  };
  /**
   * The credential an included call of this person is sent with: their cmux account token while one is held, else
   * the host's word for the owner of the machine that asked (wordFor), else undefined.
   */
  const includedCredential = async (userId: string | null | undefined): Promise<string | undefined> => {
    const token = accountToken(userId);
    if (token) return token;
    return wordFor(userId, machineOf.get(personOf(userId)));
  };
  /**
   * Whose plan pays an included call, as one fixed word for the log: the person's "own" (their token, or the host's
   * word on a machine of theirs), the machine "owner's", or "unknown" where the machine has no known owner.
   */
  const payerOf = (userId: string | null | undefined, machineId: string, byWord: boolean): "own" | "owner's" | "unknown" => {
    if (!byWord) return "own";
    const owner = ctx.control.machineOwner(machineId)?.ownerId;
    return !owner ? "unknown" : owner === userId ? "own" : "owner's";
  };
  /** Keep a person's cmux account token (only a JWT that has not expired; its signature is the router's to check). */
  const setAccountToken = (userId: string | null | undefined, token: unknown): AccountTokenResult => {
    if (typeof token !== "string" || !token) return { error: "token must be a non-empty string" };
    const expiresAt = jwtExpiry(token);
    if (expiresAt === null) return { error: "token is not a cmux account token" };
    if (expiresAt <= Date.now()) return { error: "token has expired" };
    accounts.set(personOf(userId), { token, expiresAt });
    // The refused one handed over again is no new sign-in: the mark stands.
    if (refusedToken.get(personOf(userId)) !== hashOf(token)) refusedToken.delete(personOf(userId));
    return { ok: true, expiresAt };
  };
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
    letGoOfLeft(now);
    for (const [id, c] of own)
      if (!ctx.control.getThread(id) || now - c.usedAt > 7 * 24 * 3600_000) {
        own.delete(id);
        ownStore?.del(id);
      }
  };

  // ---------- credentials ----------

  const credentialConflict = "Start a new chat to use a personal login instead of a cmux inference mode.";
  const setCredentials = (threadId: string, c: ModelCredentials) => {
    // All paths, including live credential refreshes, must stop before storing or forwarding the secret.
    const thread = ctx.control.getThread(threadId);
    if (thread?.inferenceMode || thread?.pendingInference) throw new Error(credentialConflict);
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
    // With a start, whose first turn begins once the harness is up, or sent again under a turn.
    const status = ctx.control.getThread(threadId)?.status;
    if (status === "starting" || status === "working" || waiting.has(threadId)) keep(threadId);
    return families;
  };
  const clearCredentials = (threadId: string) => {
    letGo(threadId);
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
  ): { cred: Credential; source: Source } | { error: string; need?: ModelLoginNeeded["reason"] } => {
    if (thread?.inferenceMode && (family !== "anthropic" || !included() || pinned.has(`${thread.id}:${family}`)))
      return { error: "This chat needs its selected cmux model route. Open a new chat to use your own login." };
    if (thread && pinned.has(`${thread.id}:${family}`)) {
      const o = own.get(thread.id);
      const cred = o?.creds[family];
      if (!o || !cred) return { error: "This chat runs on your own model login, and the control plane no longer holds it. Send it again to continue.", need: "missing" };
      if (o.expiresAt !== null && o.expiresAt < Date.now()) return { error: "Your model login for this chat has expired. Send a fresh one to continue.", need: "expired" };
      o.usedAt = Date.now();
      return { cred, source: "own" };
    }
    // No login of its own: the models the person's cmux plan includes, when this control plane reaches them.
    if (family === "anthropic" && included()) {
      const token = accountToken(thread?.createdBy);
      if (token) return { cred: { family, kind: "included", secret: token }, source: "included" };
      // No token held (this plane restarted, or the person's cmux is closed): the host's word for the machine's
      // owner serves the call, asked for in the proxy (the secret is filled there).
      if (includedVouches()) return { cred: { family, kind: "included", secret: "" }, source: "included" };
      if (thread?.inferenceMode || !platform[family]) return { error: SIGNED_OUT };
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
   * One call to the cmux model router as the person: with the token their bridge handed on, or the one this
   * request carries (MODEL_ROUTE_ACCOUNT_HEADER, kept like `account.token`). The router's answer is passed on.
   */
  const router = async (
    req: Request | null,
    userId: string | null | undefined,
    path: string,
    put?: unknown,
    method?: "PUT" | "POST",
  ): Promise<{ status: number; body: unknown } | { reason: "not_configured" | "signed_out" | "upstream" }> => {
    const base = included();
    if (!base) return { reason: "not_configured" };
    const handed = req?.headers.get(MODEL_ROUTE_ACCOUNT_HEADER);
    if (handed) setAccountToken(userId, handed);
    const token = await includedCredential(userId);
    if (!token) return { reason: "signed_out" };
    const send = (bearer: string) =>
      includedFetch(`${base}${path}`, {
        method: put === undefined ? "GET" : (method ?? "PUT"),
        headers: { authorization: `Bearer ${bearer}`, accept: "application/json", ...(put === undefined ? {} : { "content-type": "application/json" }) },
        ...(put === undefined ? {} : { body: JSON.stringify(put) }),
        signal: AbortSignal.timeout(10_000),
      });
    try {
      let res = await send(token);
      if (res.status === 401) {
        refuseAccountToken(userId, token);
        const other = await includedCredential(userId);
        if (other && other !== token) res = await send(other);
      }
      const body = (await res.json().catch(() => null)) as unknown;
      if (res.status === 401 || (path === "/retention" && res.status === 404)) return { status: res.status, body };
      if (res.status >= 500 || body === null) return { reason: "upstream" };
      return { status: res.status, body };
    } catch {
      return { reason: "upstream" };
    }
  };

  // Only a complete catalog and retention read can name a legacy chat's default. A balance does not
  // authorize a prepaid call, even when every model can run on credits and no free route is available.
  type Catalog = { model?: string; offered?: ReadonlySet<string>; freeMode?: "free" | "free_zdr"; paidPlan?: boolean; signedOut?: boolean };
  const defaults = new Map<string, Catalog & { at: number }>();
  const reading = new Map<string, Promise<InferenceStatus>>();
  const readInference = async (req: Request | null, userId: string | null | undefined): Promise<InferenceStatus> => {
    const [inc, ret] = await Promise.all([router(req, userId, "/included"), router(req, userId, "/retention")]);
    if ("reason" in inc) return { state: "unavailable", reason: inc.reason };
    if (inc.status === 401 || ("reason" in ret ? ret.reason === "signed_out" : ret.status === 401)) return { state: "unavailable", reason: "signed_out" };
    const unavailable = { state: "unavailable", reason: "upstream" } as const;
    if (inc.status !== 200) return unavailable;
    const included = inc.body as Exclude<IncludedModels, { state: "unavailable" }>;
    const paidPlan = typeof included.plan === "string" && Object.hasOwn(PLAN_PRICING, included.plan);
    if (included.state !== "off" && included.state !== "none" && included.state !== "included") return unavailable;
    if (included.state === "included" && included.plan !== "free" && !paidPlan) return unavailable;
    if (!Array.isArray(included.models) || !included.models.every((m) => typeof m?.id === "string" && m.id.trim())) return unavailable;
    // A legacy deployment may have no retention endpoint. An outage must never be mistaken for ZDR.
    if ("reason" in ret || (ret.status !== 200 && ret.status !== 404)) return unavailable;
    const data = ret.status === 200 ? (ret.body as InferenceRetention) : null;
    if (data !== null && typeof data.available !== "boolean") return unavailable;
    if (data?.available && (!Array.isArray(data.models) || !data.models.every((m) => typeof m?.id === "string"))) return unavailable;
    const retention = data?.free ? { ...data, retained_multiplier: null } : data;
    const offered = new Set(included.models.map((m) => m.id));
    const model = routerDefault(included);
    const offer = includedOffers(included, retention, includedModel(ctx.env, "", model, offered));
    const first = offer.find((m) => m.preselect === "no_login" && !m.credits_required);
    if (userId && included.state === "included") {
      if (included.plan === "free" && (first?.inference_mode === "free" || first?.inference_mode === "free_zdr")) {
        // Agent aliases and background calls stay on the same free route as the picker's default.
        const sameMode = new Set(offer.filter((m) => m.inference_mode === first.inference_mode && !m.credits_required).map((m) => m.model));
        defaults.set(userId, { model: first.model, offered: sameMode, freeMode: first.inference_mode, at: Date.now() });
      } else if (offered.size && paidPlan) {
        defaults.set(userId, { model, offered, paidPlan: true, at: Date.now() });
      }
    }
    const trial = included.zdr_trial ?? retention?.zdr_trial;
    return {
      state: included.state === "included" && !offer.length ? "none" : included.state,
      tier: retention?.active ? "retained" : "zdr",
      ...(first ? { default: { agent: first.agent, model: first.model, tier: first.tier, consent_needed: first.tier === "retained" && !retention?.active } } : {}),
      offer,
      included,
      retention,
      ...(trial ? { zdr_trial: trial } : {}),
    };
  };

  /** The picker and a concurrent first turn share the answer. Never renew an expired plan on a failed read. */
  const refreshInference = (req: Request | null, userId: string | null | undefined): Promise<InferenceStatus> => {
    if (!userId) return readInference(req, userId);
    const pending = reading.get(userId);
    if (pending) return pending;
    defaults.delete(userId);
    const read = readInference(req, userId).finally(() => reading.delete(userId));
    reading.set(userId, read);
    return read;
  };
  const includedOf = async (userId: string | null | undefined): Promise<Catalog> => {
    if (!userId) return {};
    const known = defaults.get(userId);
    // A cached free choice can only restrict the call. Reconfirm an unscoped paid choice each
    // time so a downgrade cannot turn it into implicit credit spend on a Free account.
    if (known?.freeMode && Date.now() - known.at < 300_000) return known;
    const status = await refreshInference(null, userId);
    if (status.state === "unavailable" && status.reason === "signed_out") return { signedOut: true };
    return defaults.get(userId) ?? {};
  };

  /** What the router says of the person now, for a refusal's `limit` and the account area: null where it says nothing. */
  const routerRead = async <T>(req: Request | null, userId: string | null | undefined, path: string): Promise<T | null> => {
    const r = await router(req, userId, path);
    return "reason" in r || r.status !== 200 ? null : (r.body as T);
  };
  // A plan this pricing does not cover (Team, a classic plan, a pass, none) is offered NEXT Plus.
  const upgradeOf = (plan: string | null | undefined) => (plan && Object.hasOwn(PLAN_PRICING, plan) ? PLAN_PRICING[plan as PricedPlanId].upgrade_to : OTHER_PLAN_UPGRADE_TO);
  /** `details.limit` of a model-usage refusal (pricing.ts LimitDetails): the plan, what lifts it, and the credits there are. */
  const limitOf = async (userId: string | null | undefined, refusal: TierRefusal): Promise<LimitDetails | null> => {
    if (refusal.code === INFERENCE_CONSENT_CODE || refusal.code === INFERENCE_UNAVAILABLE_CODE) return null;
    const [inc, credits, ret] = await Promise.all([
      routerRead<IncludedModels>(null, userId, "/included"),
      routerRead<RouterCredits>(null, userId, "/credits"),
      routerRead<InferenceRetention>(null, userId, "/retention"),
    ]);
    const plan = inc && "plan" in inc ? inc.plan : null;
    const up = upgradeOf(plan);
    const d = refusal.details;
    const kind = refusal.code === INFERENCE_SPEND_CAP_CODE ? "spend_cap" : d.tier === "retained" ? "inference_retained" : "inference_zdr";
    const amount = typeof d.limit_usd === "number" ? d.limit_usd : typeof d.included_usd === "number" ? d.included_usd : typeof d.cap_usd === "number" ? d.cap_usd : undefined;
    const balance = credits?.balance?.balance ?? 0;
    // Shared-data mode is offered from the zero-data-retention limit where it is there and not already on.
    const canShare = kind === "inference_zdr" && ret?.available && !ret.active && (ret.free || ret.retained_multiplier);
    return {
      kind,
      // A person's own quota, or the team's allowance above it; a spend cap is the person's.
      scope: kind === "inference_zdr" && d.scope !== "person" ? "team" : "person",
      plan,
      unit: "usd",
      ...(amount === undefined ? {} : { used: amount, limit: amount }),
      ...(typeof d.window_hours === "number" ? { window_hours: d.window_hours } : {}),
      ...(typeof d.resets_at === "number" ? { resets_at: d.resets_at } : {}),
      ...(up ? { upgrade_to: up } : {}),
      // The retained tier is never sold: its way on is zero data retention, an upgrade, or the reset.
      ...(kind === "inference_retained" ? { switch_to: "zdr" as const } : credits?.enabled ? { credits: { kind: "inference" as const, balance, can_buy: credits.can_buy === true } } : {}),
      ...(canShare ? { switch_to: "retained" as const } : {}),
      ...(canShare && !ret?.free && ret?.retained_multiplier ? { retained_multiplier: ret.retained_multiplier } : {}),
    };
  };

  /**
   * The cmux model router refused an included call for a reason the person can act on (model-route/tiers.ts): said on
   * the thread in the card's code, at most once a minute, and the turn is ended (the harness could only retry it).
   */
  const refusedAt = new Map<string, number>();
  const failIncluded = async (thread: ThreadInfo, status: number, text: string) => {
    const refusal = tierRefusal(status, text);
    if (!refusal) return;
    const now = Date.now();
    const said = `${thread.id} ${refusal.code} ${refusal.details.tier ?? refusal.details.reason ?? ""} ${refusal.details.window_hours ?? ""}`;
    if (now - (refusedAt.get(said) ?? 0) < 60_000) return;
    refusedAt.set(said, now);
    const limit = await limitOf(thread.createdBy, refusal).catch(() => null);
    ctx.control.append(thread.id, { t: "error", message: refusal.message, code: refusal.code, details: { ...refusal.details, ...(limit ? { limit } : {}) } });
    ctx.control.cancel(thread.id);
  };

  /** Why no word serves this chat's person: their token was refused, or none is held and no host vouched. */
  const withoutWord = (thread: ThreadInfo): SignedOutReason => (refusedToken.has(personOf(thread.createdBy)) ? "token_refused" : "no_vouch");

  /**
   * The router takes nobody's word for this chat's person (no account token or a refused one, and no vouch): said on
   * the thread in the sign-in card's code, at most once a minute, and the turn is ended. Without it the chat showed
   * the agent's own "Authentication required", which names no way on. `reason` is one fixed word, for the log and the
   * event's details: which of the two it was.
   */
  const failSignedOut = (thread: ThreadInfo, reason: SignedOutReason) => {
    const now = Date.now();
    const said = `${thread.id} ${SIGNED_OUT_CODE}`;
    if (now - (refusedAt.get(said) ?? 0) < 60_000) return;
    refusedAt.set(said, now);
    console.error(`model route: included call refused: ${reason}`);
    ctx.control.append(thread.id, { t: "error", message: SIGNED_OUT, code: SIGNED_OUT_CODE, details: { reason } });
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
    // An included upstream called in process has no connection to open.
    const inc = included();
    if (inc && includedInProcess() && origin === new URL(inc).origin) return;
    const now = Date.now();
    if (now - (warmedAt.get(origin) ?? 0) < 20_000) return;
    warmedAt.set(origin, now);
    fetch(origin, { method: "HEAD", redirect: "manual" }).then(
      (res) => void res.body?.cancel(),
      () => {},
    );
  };

  /** A stale id or an ambiguous legacy request must never borrow another chat's retention or billing route. */
  const attribute = (req: Request, machineId: string): ThreadInfo | null | undefined => {
    const named = req.headers.get(MODEL_ROUTE_THREAD_HEADER);
    if (named !== null) {
      const t = ctx.control.getThread(named);
      return t?.machineId === machineId ? t : undefined;
    }
    const a = active.get(machineId);
    const at = a ? ctx.control.getThread(a) : undefined;
    // Current harnesses name the thread. Older ones can safely use the last active chat only where
    // the same account and inference restriction apply to all chats on this machine.
    if (!included() && at?.machineId === machineId) return at;
    const chats = ctx.control.listThreads().filter((x) => x.machineId === machineId);
    const latest = at?.machineId === machineId ? at : chats[0];
    if (!latest) return null;
    if (chats.some((t) => t.inferenceMode !== latest.inferenceMode || t.createdBy !== latest.createdBy)) return undefined;
    active.set(machineId, latest.id);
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

  /** The token a machine's sessions are given: one per machine for this control plane's life, so a prompt mints nothing. */
  const sessionToken = (machineId: string) => {
    let token = resumeTokens.get(machineId);
    if (!token) resumeTokens.set(machineId, (token = mint(machineId)));
    return token;
  };

  // ---------- the proxy ----------

  /**
   * An included call says the thread's reasoning level to the router: Claude Code offers no levels for a model it
   * does not know, so the level picked for the chat (the thread's `effort`) cannot arrive in its request. With none
   * picked the model runs at its own default. Whatever the machine sent in this header is replaced.
   */
  const includedHeaders = (h: Headers, thread: ThreadInfo | null, mode?: ThreadInfo["inferenceMode"] | "plan_zdr"): Headers => {
    h.set(MODEL_ROUTE_EFFORT_HEADER, thread?.effort || "default");
    // A machine cannot override the route, including by supplying its own header.
    if (mode) h.set(MODEL_ROUTE_INFERENCE_HEADER, mode);
    return h;
  };

  const proxy =
    (api: Api): RouteHandler =>
    async (req, rc) => {
      const t0 = performance.now();
      const { family } = api;
      const machine = check(req);
      if (typeof machine === "string")
        return routeError(family, 401, "authentication_error", machine === "expired" ? "The model route token has expired." : "A valid model route token is required.");
      const thread = attribute(req, machine.id);
      if (thread === undefined) return routeError(family, 400, "invalid_request_error", "This model call needs a valid chat ID for this machine.");
      // The machine may already have switched while its acknowledgement is still in flight.
      // Never route that call with the previous billing choice or the account's default.
      const priorModel = thread?.model;
      const priorMode = thread?.inferenceMode;
      const retryModel = () => routeError(family, 503, "api_error", "Waiting for the agent to confirm the model. Try again.");
      if (api.method === "POST" && thread?.pendingInference) return retryModel();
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
      if ("error" in r) {
        if (r.error === SIGNED_OUT && api.metered && thread) failSignedOut(thread, withoutWord(thread));
        return routeError(family, 401, "authentication_error", r.error);
      }
      let { cred } = r;
      const { source } = r;
      let byWord = false; // the call is sent on the host's word, not on the person's account token
      if (source === "included") {
        if (thread?.createdBy !== undefined) machineOf.set(personOf(thread.createdBy), machine.id);
        if (!cred.secret) {
          const vouched = await wordFor(thread?.createdBy, machine.id);
          if (!vouched) {
            if (api.metered && thread) failSignedOut(thread, withoutWord(thread));
            return routeError(family, 401, "authentication_error", SIGNED_OUT);
          }
          cred = { ...cred, secret: vouched };
          byWord = true;
        }
      }
      // A model call can be silent for longer than the server's idle timeout (thinking, a long tool-free answer).
      rc.setIdleTimeout?.(0);

      // The request body is read whole and sent with its length (some upstreams refuse a chunked
      // request). Nothing can answer before the last request byte anyway; the response is what streams.
      const read = req.method === "GET" ? undefined : await req.arrayBuffer().catch(() => null);
      if (read === null) return routeError(family, 400, "invalid_request_error", "The request body could not be read.");
      // The router names models `vendor/model`: a Claude harness's model is named its way.
      const pinnedModel = thread?.inferenceMode && thread.model?.includes("/") ? thread.model : undefined;
      const inc = source === "included" && !pinnedModel ? await includedOf(thread?.createdBy) : undefined;
      // Reading the request, refreshing the login or fetching the catalog can race a model change.
      // Two requests can also share the same trial lookup. The first pins exactly the free
      // trial the second is about to use, without a model change or permission to spend.
      const sameTrial = !priorMode && thread?.inferenceMode === "free_zdr" && inc?.freeMode === "free_zdr";
      if (api.method === "POST" && (thread?.pendingInference || thread?.model !== priorModel || (thread?.inferenceMode !== priorMode && !sameTrial)))
        return retryModel();
      // Today's preference cannot tell us whether an older chat contains ZDR turns.
      // Never send its history on a shared route. A free trial can only narrow its use.
      if (source === "included" && api.method === "POST" && !thread?.inferenceMode) {
        // The catalog can be the first request to discover a revoked sign-in. Give the chat
        // the same sign-in card as a refused model call, without sending the prompt upstream.
        if (inc?.signedOut) {
          if (api.metered && thread) failSignedOut(thread, r.cred.secret ? "token_refused" : "vouch_refused");
          return routeError(family, 401, "authentication_error", SIGNED_OUT);
        }
        if (inc?.freeMode === "free") return routeError(family, 400, "invalid_request_error", NEW_INFERENCE_CHAT);
        if (!inc?.freeMode && !inc?.paidPlan)
          return routeError(family, 503, "api_error", "The included model route could not be confirmed. Try again.");
        if (thread && api.metered && inc?.freeMode === "free_zdr") ctx.control.updateThread(thread.id, { inferenceMode: inc.freeMode });
      }
      const inferenceMode = thread?.inferenceMode ?? (inc?.freeMode === "free_zdr" ? "free_zdr" : undefined);
      // The platform rechecks the plan at admission. A concurrent downgrade must not
      // turn an unmarked chat into a prepaid request, even if the wallet has funds.
      const requestMode = inferenceMode ?? (inc?.paidPlan ? "plan_zdr" : undefined);
      // A scoped selection applies to the harness's alias and background calls too. The machine cannot
      // redirect an explicitly selected Particle chat to a paid default or a different provider.
      const selected = inferenceMode && thread?.model?.includes("/") ? thread.model : undefined;
      const body = source === "included" ? includedBody(ctx.env, read, inc?.model, inc?.offered, selected) : read;
      const abort = new AbortController();
      const onAbort = () => abort.abort();
      req.signal.addEventListener("abort", onAbort);
      const done = (status: number, outcome: UsageRecord["outcome"], usage: Usage | null, ttfbMs: number | null) => {
        req.signal.removeEventListener("abort", onAbort);
        if (api.metered) record({ machine, thread, api, credential: source, status, outcome, usage, ttfbMs, durationMs: performance.now() - t0 });
      };

      const send = () =>
        (source === "included" ? includedFetch : fetch)(upstreamUrl(ctx.env, cred, api.path, rc.url.search), {
          method: req.method,
          headers: source === "included" ? includedHeaders(upstreamHeaders(req.headers, cred), thread, requestMode) : upstreamHeaders(req.headers, cred),
          body,
          signal: abort.signal,
          redirect: "manual",
        });
      let up: Response;
      try {
        up = await send();
        // The router refused the account token held for the person: one that came meanwhile, or on their own machine
        // the host's word, serves the call (wordFor). No model ran on the refused call, so it is sent again whole.
        if (up.status === 401 && source === "included" && r.cred.secret) {
          refuseAccountToken(thread?.createdBy, r.cred.secret);
          const held = accountToken(thread?.createdBy);
          const next = held ?? (await wordFor(thread?.createdBy, machine.id));
          if (next) {
            byWord = !held;
            void up.body?.cancel().catch(() => {});
            cred = { ...cred, secret: next };
            up = await send();
          }
        }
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
      if (up.status === 401 && source === "included" && api.metered && thread) failSignedOut(thread, r.cred.secret ? "token_refused" : "vouch_refused");
      // For counting who pays: one fixed word per answered model call, no person, chat or machine.
      if (up.ok && source === "included" && api.metered) console.log(`model route: included call paid by: ${payerOf(thread?.createdBy, machine.id, byWord)}`);
      // The router's own refusal of an included call (a quota, a spend cap, an agreement still needed, or no provider
      // able to take it now) is small JSON: read whole, said on the thread, and handed to the harness as it came.
      if (source === "included" && (up.status === 402 || up.status === 403 || up.status === 429 || up.status === 503)) {
        const text = await up.text().catch(() => "");
        done(up.status, "error", null, ttfbMs);
        if (thread) await failIncluded(thread, up.status, text);
        return new Response(text, { status: up.status, headers });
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

    validateInferenceMode(threadId, start) {
      if ((start as CreateThreadModelFields | undefined)?.credentials || FAMILIES.some((family) => pinned.has(`${threadId}:${family}`)))
        throw new Error(credentialConflict);
    },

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
      for (const id of [...kept.keys()]) letGo(id);
      waiting.clear();
      own.clear();
      accounts.clear();
      refusedToken.clear();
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
      // The session is given the route for its family, whatever the machine was booted with. Own login on a machine
      // not booted with it needs that; so does a machine made before the family was routed here (a standby from
      // before included models were turned on, or before a platform key was set), whose first chat otherwise ended
      // "Authentication required".
      if (mode() === "off") return;
      if (!routed().includes(family) && !pinned.has(`${thread.id}:${family}`)) return;
      return { env: ownEnv(sessionToken(machine.id), family, thread.id) };
    },

    // Own login on a machine not booted with the route: a session the machine lost needs the route again. One
    // token per machine for this control plane's life, so a prompt mints nothing.
    sessionEnv(thread) {
      const family = familyOf(thread.agent);
      if (family === "openai" && direct.has(thread.id)) return directEnv(thread.id);
      if (!family || !thread.machineId || mode() === "off") return undefined;
      // A routed family's values are in the machine's own environment from its boot. A machine made before the
      // family was routed here (a standby from before included models were turned on, or before a platform key was
      // set) has none, and its first chat ended "Authentication required": every session is given the route too.
      if (!routed().includes(family) && !pinned.has(`${thread.id}:${family}`)) return undefined;
      return ownEnv(sessionToken(thread.machineId), family, thread.id);
    },

    onThreadEvent(thread, e) {
      const { ev } = e;
      const status = ev.t === "status" ? ev.status : undefined;
      if (ev.t === "user") {
        const w = waiting.get(thread.id) ?? { ids: new Set<string>(), at: 0 };
        if (ev.id) waiting.set(thread.id, { ids: w.ids.add(ev.id), at: Date.now() });
        keep(thread.id);
      } else if (ev.t === "turn_start") {
        const w = waiting.get(thread.id);
        if (ev.id) w?.ids.delete(ev.id);
        if (!ev.id || !w?.ids.size) waiting.delete(thread.id);
        keep(thread.id);
      } else if (status === "working") keep(thread.id);
      else if (status === "error") {
        waiting.delete(thread.id);
        letGo(thread.id);
      } else if ((ev.t === "turn_end" || status === "ready" || status === "idle") && !waiting.has(thread.id)) letGo(thread.id);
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
      if (msg.ns === MODEL_ROUTE_NS && msg.type === MODEL_ROUTE_ACCOUNT_TOKEN) {
        // The person's own token, kept as theirs: it only ever signs their own threads' calls.
        const body = setAccountToken(client.principal?.userId, (msg.body as AccountTokenUpdate | undefined)?.token);
        if (msg.id) client.send({ op: "ext", ns: MODEL_ROUTE_NS, type: `${MODEL_ROUTE_ACCOUNT_TOKEN}.result`, id: msg.id, body });
        return;
      }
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
            included: !!included(),
          }),
        "GET /v1/model-route/included": async (_req, rc) => {
          const base = included();
          const unavailable = (reason: "not_configured" | "signed_out" | "upstream"): IncludedModels => ({ state: "unavailable", reason });
          if (!base) return json(unavailable("not_configured"));
          const token = accountToken(rc.principal?.userId);
          if (!token) return json(unavailable("signed_out"));
          try {
            const res = await includedFetch(`${base}/included`, {
              headers: { authorization: `Bearer ${token}`, accept: "application/json" },
              signal: AbortSignal.timeout(10_000),
            });
            if (!res.ok) return json(unavailable("upstream"));
            return json((await res.json()) as IncludedModels);
          } catch {
            return json(unavailable("upstream"));
          }
        },
        // A caller with no live connection (a CLI) hands the person's cmux account token before a start or a prompt,
        // as the bridge's `account.token` does: kept in memory as theirs, and nothing of it is answered.
        "PUT /v1/model-route/account": (req, rc) => {
          if (!included()) return json({ error: "this control plane has no included models" }, 404);
          const r = setAccountToken(rc.principal?.userId, req.headers.get(MODEL_ROUTE_ACCOUNT_HEADER));
          return json(r, "error" in r ? 400 : 200);
        },
        "GET /v1/model-route/retention": async (req, rc) => {
          const r = await router(req, rc.principal?.userId, "/retention");
          return "reason" in r ? json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409) : json(r.body, r.status);
        },
        "PUT /v1/model-route/retention": async (req, rc) => {
          // A parse error can quote the body, so it is not echoed. Only the three known fields are passed on.
          const b = (await req.json().catch(() => null)) as InferenceRetentionChange | null;
          if (!b || typeof b !== "object") return json({ error: "invalid JSON" }, 400);
          const change: InferenceRetentionChange = {};
          if (typeof b.consent === "boolean") change.consent = b.consent;
          if (typeof b.team_enabled === "boolean") change.team_enabled = b.team_enabled;
          if (b.overage_cap_usd === null || typeof b.overage_cap_usd === "number") change.overage_cap_usd = b.overage_cap_usd;
          if (!Object.keys(change).length) return json({ error: "name consent, team_enabled or overage_cap_usd" }, 400);
          const r = await router(req, rc.principal?.userId, "/retention", change);
          return "reason" in r ? json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409) : json(r.body, r.status);
        },
        // Prepaid credits as the router keeps them for the person's team (model usage, and machine minutes apart).
        "GET /v1/model-route/credits": async (req, rc) => {
          const r = await router(req, rc.principal?.userId, "/credits");
          return "reason" in r ? json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409) : json(r.body, r.status);
        },
        // A person grants their own team credits: the router refuses it everywhere but development.
        "POST /v1/model-route/credits/grant": async (req, rc) => {
          const b = (await req.json().catch(() => null)) as { kind?: unknown; credits?: unknown; key?: unknown; pack?: unknown } | null;
          if (!b || typeof b.credits !== "number" || typeof b.key !== "string") return json({ error: "name credits and key" }, 400);
          if (b.kind !== undefined && !isCreditKind(b.kind)) return json({ error: "kind must be inference or machine_minutes" }, 400);
          const grant = { credits: b.credits, key: b.key, ...(b.kind === undefined ? {} : { kind: b.kind }), ...(typeof b.pack === "string" ? { pack: b.pack } : {}) };
          const r = await router(req, rc.principal?.userId, "/credits/grant", grant, "POST");
          return "reason" in r ? json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409) : json(r.body, r.status);
        },
        // The payment page of one pack (the router's `credits/checkout`): its URL, or the router's refusal as it is
        // ("purchases are not available here" wherever no payment is taken). The credits come from the paid event.
        // A generic pack plus an explicit machine wallet buys minutes. Never drop an unrecognized kind and
        // accidentally turn it into the default model-usage checkout.
        "POST /v1/model-route/credits/checkout": async (req, rc) => {
          const b = (await req.json().catch(() => null)) as { kind?: unknown; pack?: unknown; success_url?: unknown; cancel_url?: unknown } | null;
          if (!b || typeof b.pack !== "string" || typeof b.success_url !== "string" || typeof b.cancel_url !== "string") return json({ error: "name pack, success_url and cancel_url" }, 400);
          if (b.kind !== undefined && !isCreditKind(b.kind)) return json({ error: "kind must be inference or machine_minutes" }, 400);
          if (b.kind === "inference" && b.pack.startsWith("pack_minutes_")) return json({ error: "the pack and credit kind disagree" }, 400);
          const r = await router(req, rc.principal?.userId, "/credits/checkout", { pack: b.pack, ...(b.kind === undefined ? {} : { kind: b.kind }), success_url: b.success_url, cancel_url: b.cancel_url }, "POST");
          if ("reason" in r) return json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409);
          if (r.status === 200) return json(r.body);
          // The router's refusal in this API's shape: its words as `error`, its code beside them.
          const e = ((r.body as { error?: unknown }).error ?? {}) as { code?: unknown; message?: unknown };
          return json({ error: typeof e.message === "string" ? e.message : "the pack could not be bought", ...(typeof e.code === "string" ? { code: e.code } : {}) }, r.status);
        },
        // Machine-minute credits become machine time of the team's month: taken from the router's ledger once (the key
        // is made here), then added to the plan's meter. What the ledger did not have is not added.
        "POST /v1/model-route/credits/redeem": async (req, rc) => {
          const b = (await req.json().catch(() => null)) as { credits?: unknown } | null;
          if (!b || typeof b.credits !== "number" || !Number.isInteger(b.credits) || b.credits <= 0) return json({ error: "name credits, a whole number above 0" }, 400);
          const plans = ctx.control.features.some((f) => f.name === "plans") ? plansFor(ctx) : null;
          const teamId = rc.principal?.teamId;
          if (!teamId) return json({ error: "machine time is not metered here" }, 409);
          // With no meter of its own (the hosted Cloud: the platform's pool of machine minutes is the meter), the
          // platform is asked to add the minutes to the team's pool itself (`apply`); where it holds none either, it
          // takes nothing and says so.
          const r = await router(req, rc.principal?.userId, "/credits/spend", { credits: b.credits, key: crypto.randomUUID(), ...(plans ? {} : { apply: true }) }, "POST");
          if ("reason" in r) return json({ state: "unavailable", reason: r.reason }, r.reason === "upstream" ? 502 : 409);
          if (!plans && r.status === 403 && (r.body as { error?: { code?: unknown } }).error?.code === "credits.machine_time_not_metered") return json({ error: "machine time is not metered here" }, 409);
          if (r.status !== 200) return json(r.body, r.status);
          const done = r.body as { spent: number; minutes: number; balance: CreditBalance; applied?: boolean };
          plans?.addMinutes(teamId, done.minutes);
          return json(done);
        },
        // Everything the account's billing area shows, in one answer (pricing.ts AccountUsage).
        "GET /v1/account/usage": async (req, rc) => {
          const me = rc.principal?.userId;
          const planRoute = ctx.control.features.find((f) => f.name === "plans")?.routes?.(ctx)["GET /v1/plan"];
          const [inc, ret, credits, planRes] = await Promise.all([
            routerRead<IncludedModels>(req, me, "/included"),
            routerRead<InferenceRetention>(req, me, "/retention"),
            routerRead<RouterCredits>(req, me, "/credits"),
            typeof planRoute === "function"
              ? Promise.resolve(planRoute(req, rc))
                  .then((r) => (r.ok ? (r.json() as Promise<PlanResponse>) : null))
                  .catch(() => null)
              : null,
          ]);
          const planId = (inc && "plan" in inc ? inc.plan : null) ?? (planRes && planRes.planId !== "none" ? planRes.planId : null);
          const priced = planId && Object.hasOwn(PLAN_PRICING, planId) ? PLAN_PRICING[planId as PricedPlanId] : null;
          const bars: UsageBar[] = [];
          const windows = (kind: "inference_zdr" | "inference_retained", quota: InferenceRetention["quota"]) => {
            for (const q of quota)
              bars.push({ kind, scope: "person", unit: "usd", used: q.used_usd, limit: q.limit_usd, ...(q.kind === "five_hours" ? { window_hours: 5 } : q.kind === "week" ? { window_hours: 168 } : {}), resets_at: q.resets_at });
          };
          // Both tiers are the person's own meters with the same windows. A router that counts zero data retention
          // per team only has the team's month and day instead.
          if (ret?.zdr_quota?.length) windows("inference_zdr", ret.zdr_quota);
          else if (inc && "monthly_usd" in inc) {
            if (inc.monthly_usd > 0) bars.push({ kind: "inference_zdr", scope: "team", unit: "usd", used: inc.used_usd, limit: inc.monthly_usd, resets_at: inc.resets_at });
            if (inc.daily_usd > 0) bars.push({ kind: "inference_zdr", scope: "team", unit: "usd", used: inc.used_today_usd, limit: inc.daily_usd, window_hours: 24, resets_at: null });
          }
          if (ret?.available) windows("inference_retained", ret.quota);
          // Machines: only a number the plan says is a bar. A plan with no cap on something has no bar for it.
          if (planRes?.limits) {
            const cap = (n: number) => Number.isFinite(n) && n < Number.MAX_SAFE_INTEGER;
            if (cap(planRes.limits.maxActive)) bars.push({ kind: "machines", scope: "team", unit: "machines", used: planRes.usage.active, limit: planRes.limits.maxActive, resets_at: null });
            if (cap(planRes.limits.maxSaved)) bars.push({ kind: "saved_machines", scope: "team", unit: "machines", used: planRes.usage.saved, limit: planRes.limits.maxSaved, resets_at: null });
            if (planRes.limits.hoursIncluded !== null)
              bars.push({ kind: "machine_minutes", scope: "team", unit: "minutes", used: Math.round(planRes.usage.hoursUsed * 60), limit: Math.round(planRes.limits.hoursIncluded * 60), resets_at: planRes.usage.periodEnd });
          }
          const o = ret?.overage;
          return json({
            version: PRICING_VERSION,
            plan: { id: planId, label: priced?.label ?? (inc && "plan_label" in inc ? inc.plan_label : null), price_usd: priced?.price_usd ?? (planId === "free" ? 0 : null), upgrade_to: upgradeOf(planId) },
            bars,
            credits: { balance: credits?.balance?.balance ?? 0, can_buy: credits?.can_buy === true, expires_at: credits?.balance?.expires_at ?? null },
            ...(credits?.machine_minutes && typeof credits.machine_minutes.minutes === "number"
              ? { machine_credits: { minutes: credits.machine_minutes.minutes, can_buy: credits.machine_minutes.can_buy === true, expires_at: credits.machine_minutes.expires_at ?? null } }
              : {}),
            retained: {
              available: !!ret?.available,
              ...(ret?.free ? { free: true } : {}),
              providers: ret?.providers ?? [],
              agreed_at: ret?.consented_at ?? null,
              team_required: !!ret?.team_required,
              team_enabled: !!ret?.team_enabled,
              can_manage_team: !!ret?.can_manage_team,
              active: !!ret?.active,
            },
            retained_multiplier: ret?.free ? null : ret?.retained_multiplier ?? null,
            estimated_prompts: ret?.estimated_prompts ?? { zdr: null, retained: null },
            // Not built: nothing tops a balance up by itself, so it is never offered (the caps are the plan's, kept for
            // the day it is).
            auto_top_up: { available: false, enabled: false, cap_usd: o?.cap_usd ?? 0, default_cap_usd: o?.default_cap_usd ?? 0, max_cap_usd: o?.max_cap_usd ?? 0, used_usd: o?.used_usd ?? 0 },
            // Buying is the billing area's: packs are offered where credits are spent.
            packs: packsOffered(credits),
            can_buy: credits?.can_buy === true,
            can_grant: !!credits?.can_grant,
          } satisfies AccountUsage);
        },
        "GET /v1/model-route/inference": async (req, rc) => json(await refreshInference(req, rc.principal?.userId)),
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

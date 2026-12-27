import type { ModelFamily } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_CREDENTIAL_NAMES, MODEL_ROUTE_INFERENCE_HEADER, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";

// Upstream credentials and the header rewrite. A credential lives only in this process's
// memory. Nothing here logs, and no error text is built from a header or a credential.

export type Credential =
  | { family: "anthropic"; kind: "key"; secret: string } // x-api-key
  | { family: "anthropic"; kind: "login"; secret: string } // a Claude login token: Authorization: Bearer
  | { family: "anthropic"; kind: "included"; secret: string } // the cmux account's token, at the cmux model router
  | { family: "openai"; kind: "key"; secret: string }
  | { family: "openai"; kind: "plan"; secret: string; accountId?: string }; // a ChatGPT plan login

export type Env = Record<string, string | undefined>;

/** The platform's own credentials, from the control plane's env. */
export function platformCredentials(env: Env): Partial<Record<ModelFamily, Credential>> {
  const out: Partial<Record<ModelFamily, Credential>> = {};
  if (env.CLOUD_TS_ANTHROPIC_API_KEY) out.anthropic = { family: "anthropic", kind: "key", secret: env.CLOUD_TS_ANTHROPIC_API_KEY };
  else if (env.CLOUD_TS_ANTHROPIC_AUTH_TOKEN) out.anthropic = { family: "anthropic", kind: "login", secret: env.CLOUD_TS_ANTHROPIC_AUTH_TOKEN };
  if (env.CLOUD_TS_OPENAI_API_KEY) out.openai = { family: "openai", kind: "key", secret: env.CLOUD_TS_OPENAI_API_KEY };
  return out;
}

/**
 * A person's own credential as the client passes it (`{ env }`, the current Cloud's shape).
 * Throws on a name outside the accepted list, so a typo is not silently a platform-billed chat.
 */
export function ownCredentials(env: unknown): Partial<Record<ModelFamily, Credential>> {
  if (!env || typeof env !== "object") throw new Error("credentials.env must be an object");
  const e = env as Record<string, unknown>;
  for (const [k, v] of Object.entries(e)) {
    if (!(MODEL_CREDENTIAL_NAMES as readonly string[]).includes(k)) throw new Error(`unsupported credential name ${k}`);
    if (typeof v !== "string" || !v) throw new Error(`credential ${k} must be a non-empty string`);
  }
  const s = (k: (typeof MODEL_CREDENTIAL_NAMES)[number]) => e[k] as string | undefined;
  const out: Partial<Record<ModelFamily, Credential>> = {};
  const login = s("ANTHROPIC_AUTH_TOKEN") ?? s("CLAUDE_CODE_OAUTH_TOKEN");
  if (login) out.anthropic = { family: "anthropic", kind: "login", secret: login };
  else if (s("ANTHROPIC_API_KEY")) out.anthropic = { family: "anthropic", kind: "key", secret: s("ANTHROPIC_API_KEY")! };
  if (s("CMUX_CHATGPT_ACCESS_TOKEN"))
    out.openai = { family: "openai", kind: "plan", secret: s("CMUX_CHATGPT_ACCESS_TOKEN")!, accountId: s("CMUX_CHATGPT_ACCOUNT_ID") };
  else if (s("OPENAI_API_KEY")) out.openai = { family: "openai", kind: "key", secret: s("OPENAI_API_KEY")! };
  return out;
}

const trim = (u: string) => u.replace(/\/+$/, "");

/**
 * The cmux platform's model router (`<platform>/v1/inference`, a Messages API at `<base>/v1/messages`) that serves a
 * cmux plan's included models, or null where this control plane has none (`CLOUD_TS_INCLUDED_UPSTREAM`; `off` or
 * unset is none).
 */
let includedVia: typeof fetch | undefined;
/**
 * How the included upstream is called where it is not reached over the network: a control plane served inside the
 * platform (the hosted Cloud) hands the platform's own handler here, and names any https origin in
 * CLOUD_TS_INCLUDED_UPSTREAM. Unset: the global `fetch`.
 */
export const setIncludedFetch = (via: typeof fetch | undefined): void => {
  includedVia = via;
};
/** `fetch` for a call to the included upstream. */
export const includedFetch: typeof fetch = ((input: RequestInfo | URL, init?: RequestInit) => (includedVia ?? fetch)(input as never, init)) as typeof fetch;
let vouchVia: ((machineId: string) => Promise<string | undefined>) | undefined;
/**
 * How a machine's included call is made as its owner where the host can say who that is: a control plane served
 * inside the platform's Worker knows each machine's owner durably, and answers a short-lived credential for the
 * included upstream. A chat then runs with no cmux account token held here: after this plane restarts, and while
 * the person's own cmux is closed. Unset (a control plane of its own): only a handed account token serves a call.
 */
export const setIncludedVouch = (via: ((machineId: string) => Promise<string | undefined>) | undefined): void => {
  vouchVia = via;
};
/** The host's credential for an included call of this machine's owner, or undefined (no host vouches, or it refused). */
export const includedVouch = async (machineId: string): Promise<string | undefined> => {
  if (!vouchVia) return undefined;
  try {
    return (await vouchVia(machineId)) || undefined;
  } catch {
    return undefined;
  }
};
/** Whether a host vouches for machines' owners here. */
export const includedVouches = (): boolean => vouchVia !== undefined;
/** Whether the included upstream is called in process (no connection to open ahead of a call). */
export const includedInProcess = (): boolean => includedVia !== undefined;

export function includedUpstream(env: Env): string | null {
  const v = env.CLOUD_TS_INCLUDED_UPSTREAM?.trim();
  if (!v || v === "off") return null;
  try {
    const u = new URL(v);
    return u.protocol === "https:" || u.protocol === "http:" ? trim(u.toString()) : null;
  } catch {
    return null;
  }
}

/** Upstream base for a credential. `path` is the API path after `/v1` (e.g. `/messages`). */
export function upstreamUrl(env: Env, cred: Credential, path: string, search: string): string {
  if (cred.kind === "included") {
    // Older routers ignore the mode header on the ordinary path. Keep the entire conversation
    // on the mode-required endpoint, including token estimates and retries after a 401.
    const prefix = path === "/messages" || path === "/messages/count_tokens" ? "/pinned" : "";
    return `${includedUpstream(env) ?? ""}${prefix}/v1${path}${search}`;
  }
  if (cred.family === "anthropic") return `${trim(env.CLOUD_TS_ANTHROPIC_UPSTREAM ?? "https://api.anthropic.com")}/v1${path}${search}`;
  if (cred.kind === "plan") return `${trim(env.CLOUD_TS_CHATGPT_UPSTREAM ?? "https://chatgpt.com/backend-api/codex")}${path}${search}`;
  return `${trim(env.CLOUD_TS_OPENAI_UPSTREAM ?? "https://api.openai.com/v1")}${path}${search}`;
}

// Never forwarded: the machine's route token (in whichever header the harness put it), hop-by-hop
// headers, and anything that names the machine side of the connection.
const DROP_REQUEST = new Set([
  "authorization",
  "x-api-key",
  "cookie",
  "host",
  "connection",
  "keep-alive",
  "proxy-authorization",
  "proxy-connection",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "content-length",
  "accept-encoding",
  "forwarded",
  "x-forwarded-for",
  "x-forwarded-host",
  "x-forwarded-proto",
  "x-real-ip",
  "chatgpt-account-id",
  MODEL_ROUTE_THREAD_HEADER,
  MODEL_ROUTE_INFERENCE_HEADER,
]);
const LOGIN_BETA = "oauth-2025-04-20";

/** The harness's request headers with its route token replaced by the upstream credential. */
export function upstreamHeaders(from: Headers, cred: Credential): Headers {
  const h = new Headers();
  from.forEach((v, k) => {
    if (!DROP_REQUEST.has(k)) h.set(k, v);
  });
  // A compressed event stream would be buffered by the decoder; ask for plain bytes.
  h.set("accept-encoding", "identity");
  if (cred.family === "anthropic" && cred.kind === "key") h.set("x-api-key", cred.secret);
  else h.set("authorization", `Bearer ${cred.secret}`);
  if (cred.family === "anthropic" && cred.kind === "login") {
    const beta = (h.get("anthropic-beta") ?? "").split(",").map((s) => s.trim()).filter(Boolean);
    if (!beta.includes(LOGIN_BETA)) beta.push(LOGIN_BETA);
    h.set("anthropic-beta", beta.join(","));
  }
  if (cred.family === "openai" && cred.kind === "plan" && cred.accountId) h.set("chatgpt-account-id", cred.accountId);
  return h;
}

const DROP_RESPONSE = new Set(["content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive", "set-cookie"]);

export function downstreamHeaders(from: Headers): Headers {
  const h = new Headers();
  from.forEach((v, k) => {
    if (!DROP_RESPONSE.has(k)) h.set(k, v);
  });
  return h;
}

/**
 * The router's catalog id for the model a Claude harness asks for (cmux-platform inference/Catalog.ts names models
 * `vendor/model` and knows no Claude Code alias): a catalog id is kept; an Opus name is Claude Opus; a Haiku name (Claude
 * Code's quick background calls) is the fast model; any other is the default model: CLOUD_TS_INCLUDED_MODEL, else what
 * the router said a chat with no model login starts on (`byDefault`, its `/included` read), else DeepSeek V4 Pro.
 * `offered`: the models the router's `/included` read listed for the person, where it is known.
 */
export function includedModel(env: Env, model: string, byDefault?: string, offered?: ReadonlySet<string>): string {
  if (model.includes("/")) return model;
  const m = model.toLowerCase();
  const allowed = (id?: string) => (id && (!offered || offered.has(id)) ? id : undefined);
  const fallback = allowed(env.CLOUD_TS_INCLUDED_MODEL) ?? byDefault;
  if (m.includes("opus")) {
    const opus = env.CLOUD_TS_INCLUDED_OPUS_MODEL ?? "anthropic/claude-opus-5.5";
    // Claude Code's own default is an Opus name. Where the router does not offer Claude Opus to this person (no
    // provider serves it in the deployment, or the plan leaves it out), such a call runs on the default model instead
    // of ending "unavailable" on the chat's first turn.
    if (offered && !offered.has(opus)) return fallback ?? opus;
    return opus;
  }
  // Where the router names a default (Particle-1 on its zero data retention key), the quick calls use it too: it is
  // the model known to be served there, and it is priced as a fast model.
  if (m.includes("haiku")) return allowed(env.CLOUD_TS_INCLUDED_FAST_MODEL) ?? byDefault ?? "deepseek/deepseek-v4-flash";
  return fallback ?? "deepseek/deepseek-v4-pro";
}

/** A Messages body with its `model` named the router's way (`includedModel`); any other body is left as it is. */
export function includedBody(env: Env, body: ArrayBuffer | undefined, byDefault?: string, offered?: ReadonlySet<string>, selected?: string): ArrayBuffer | undefined {
  if (!body?.byteLength) return body;
  let json: unknown;
  try {
    json = JSON.parse(new TextDecoder().decode(body));
  } catch {
    return body;
  }
  if (!json || typeof json !== "object" || Array.isArray(json)) return body;
  const o = json as Record<string, unknown>;
  if (typeof o.model !== "string") return body;
  const model = selected ?? includedModel(env, o.model, byDefault, offered);
  if (model === o.model) return body;
  return new TextEncoder().encode(JSON.stringify({ ...o, model })).buffer as ArrayBuffer;
}

/** The `exp` of a JWT in ms since the epoch, read without checking its signature (the router checks it), or null. */
export function jwtExpiry(token: string): number | null {
  const parts = token.split(".");
  if (parts.length !== 3 || !parts.every((p) => /^[\w-]+$/.test(p))) return null;
  try {
    const claims = JSON.parse(Buffer.from(parts[1]!, "base64url").toString("utf8")) as { exp?: unknown };
    return typeof claims.exp === "number" && Number.isFinite(claims.exp) ? claims.exp * 1000 : null;
  } catch {
    return null;
  }
}

/** An error in the shape the family's SDK expects, so the harness shows the message. */
export function routeError(family: ModelFamily, status: number, type: string, message: string): Response {
  const body = family === "anthropic" ? { type: "error", error: { type, message } } : { error: { message, type, code: type } };
  return Response.json(body, { status });
}

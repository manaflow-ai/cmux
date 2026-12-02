import type { ModelFamily } from "../../../../../packages/protocol/src/ext/model-route.ts";
import { MODEL_CREDENTIAL_NAMES, MODEL_ROUTE_THREAD_HEADER } from "../../../../../packages/protocol/src/ext/model-route.ts";

// Upstream credentials and the header rewrite. A credential lives only in this process's
// memory. Nothing here logs, and no error text is built from a header or a credential.

export type Credential =
  | { family: "anthropic"; kind: "key"; secret: string } // x-api-key
  | { family: "anthropic"; kind: "login"; secret: string } // a Claude login token: Authorization: Bearer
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

/** Upstream base for a credential. `path` is the API path after `/v1` (e.g. `/messages`). */
export function upstreamUrl(env: Env, cred: Credential, path: string, search: string): string {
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

/** An error in the shape the family's SDK expects, so the harness shows the message. */
export function routeError(family: ModelFamily, status: number, type: string, message: string): Response {
  const body = family === "anthropic" ? { type: "error", error: { type, message } } : { error: { message, type, code: type } };
  return Response.json(body, { status });
}

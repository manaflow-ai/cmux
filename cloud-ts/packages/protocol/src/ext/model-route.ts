// The model route: harnesses on a machine call the model through the control plane, so no
// provider key or login is ever on the machine. Bodies of this namespace's Ext messages, the
// extra thread-start field, and the usage query shapes the web app's usage page reads.

export const MODEL_ROUTE_NS = "model-route";

/** Harness env names the control plane may set on a machine: a base URL and a route token per API family. */
export const MODEL_ROUTE_ENV_KEYS = ["ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "OPENAI_BASE_URL", "OPENAI_API_KEY"] as const;

/** Sent on a route request made for one thread, so its usage is counted on exactly that thread. */
export const MODEL_ROUTE_THREAD_HEADER = "x-cloud-ts-thread";

/** In a session's env beside the route's values: the thread, for a harness that sends headers from env names (Codex). */
export const MODEL_ROUTE_THREAD_ENV = "CLOUD_TS_MODEL_ROUTE_THREAD";

/**
 * In a session's env from the control plane, in place of the route's values: this session's model calls go from the
 * machine itself to the provider, with the login held in the machine agent's memory (never its disk, never the
 * harness's env or command line). For a login the provider takes only from where the agent runs: a ChatGPT plan's
 * backend answers a hosted control plane's address with a block page. The value is the family. The machine's
 * agent replaces it with the address and key of its own loopback relay (apps/machine/src/model-direct.ts).
 */
export const MODEL_DIRECT_ENV = "CLOUD_TS_MODEL_DIRECT";
/** control -> machine, type "direct": the login one thread's direct calls are made with. Replaces the one held. */
export type MachineDirectLogin = { threadId: string; family: ModelFamily; upstream: string; headers: Record<string, string>; expiresAt?: number };
/** control -> machine, type "direct.clear": the thread's login is forgotten. */
export type MachineDirectClear = { threadId: string };
/** machine -> control, type "direct.needed": a direct call has no usable login (see ModelLoginNeeded for `reason`). */
export type MachineDirectNeeded = { threadId: string; reason: "missing" | "expired" | "rejected" };

export type ModelFamily = "anthropic" | "openai";

/**
 * The person's own model credential, in the shape the current Cloud carries at agent start
 * (`credentials: { env }`): env-style names with secret values. Accepted names:
 * `ANTHROPIC_AUTH_TOKEN` or `CLAUDE_CODE_OAUTH_TOKEN` (a Claude login token), `ANTHROPIC_API_KEY`,
 * `OPENAI_API_KEY`, `CMUX_CHATGPT_ACCESS_TOKEN` with `CMUX_CHATGPT_ACCOUNT_ID` (a ChatGPT plan login).
 * The control plane keeps it in memory for the thread and never sends it to the machine.
 */
export type ModelCredentials = { env: Record<string, string>; expiresAt?: number };
export const MODEL_CREDENTIAL_NAMES = [
  "ANTHROPIC_AUTH_TOKEN",
  "CLAUDE_CODE_OAUTH_TOKEN",
  "ANTHROPIC_API_KEY",
  "OPENAI_API_KEY",
  "CMUX_CHATGPT_ACCESS_TOKEN",
  "CMUX_CHATGPT_ACCOUNT_ID",
] as const;

/**
 * A thread on the person's own login whose login the control plane no longer holds (it restarted, or the login
 * ran out) says so on the thread, as a `raw` event of this kind, when the agent next calls the model:
 * `data: { state: "needed", family, reason }`. The model call waits a short while: a client that holds the login
 * sends it again (`PUT /v1/model-route/threads/:id/credentials`, or `credentials.update`) and the call goes on as
 * if nothing happened. `reason`: `missing` (never held, or lost with a restart), `expired`, `rejected` (the
 * provider refused it).
 */
export const MODEL_LOGIN_EVENT = "model_login";
export type ModelLoginNeeded = { state: "needed"; family: ModelFamily; reason: "missing" | "expired" | "rejected" };
/**
 * The `code` of the thread's `error` event when no login came in time: the turn is ended (it could only sit at
 * the agent's own sign-in), and the next prompt needs the login sent first. `details: { family, reason }`.
 */
export const MODEL_LOGIN_NEEDED_CODE = "cloud_model_login_needed";

/** Extra field on `POST /v1/threads` (CreateThreadRequest) read by the model route. */
export type CreateThreadModelFields = { credentials?: ModelCredentials };

/** client -> control, type "credentials.update": a refreshed credential for a running thread. */
export type CredentialsUpdate = ModelCredentials & { threadId: string };
/** control -> client, type "credentials.update.result" (same id). */
export type CredentialsUpdateResult = { ok: true; families: ModelFamily[] } | { error: string };

/** control -> machine, type "env": new values for future harness starts (after a token rotation). */
export type MachineEnvUpdate = { set: Record<string, string> };

export type ModelUsageTotals = {
  requests: number;
  inputTokens: number; // uncached input
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
};
export type ModelUsageGroupBy = "thread" | "user" | "model" | "day" | "machine";
export type ModelUsageGroup = ModelUsageTotals & { key: string | null };
export type ModelUsageRow = {
  id: string;
  ts: number;
  threadId: string | null;
  machineId: string;
  userId: string | null;
  teamId: string | null;
  family: ModelFamily;
  api: string; // "messages", "responses", "chat.completions"
  model: string | null;
  credential: "platform" | "own";
  status: number; // upstream HTTP status; 0 when the upstream could not be reached
  outcome: "ok" | "error" | "cancelled";
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  ttfbMs: number | null; // upstream time to first response byte
  durationMs: number;
};
/** `GET /v1/model-route/usage?threadId=&userId=&machineId=&since=&until=&groupBy=&rows=` */
export type ModelUsageResponse = { totals: ModelUsageTotals; groups: ModelUsageGroup[]; rows?: ModelUsageRow[] };

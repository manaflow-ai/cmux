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

/**
 * client -> control, type "account.token": the signed-in cmux account's short-lived access token (`cmux --json auth
 * token`), sent by the cmux bridge when it starts and each time it mints a fresh one. With it the control plane runs a
 * Claude chat with no credential of its own on the models the person's cmux plan includes: the cmux platform's model
 * router (`CLOUD_TS_INCLUDED_UPSTREAM`, its `/v1/inference`), which admits a NEXT Plus, Pro or Max team and counts the
 * plan's credits. Kept in memory only, per person, until it expires; never sent to a machine.
 */
export const MODEL_ROUTE_ACCOUNT_TOKEN = "account.token";
export type AccountTokenUpdate = { token: string };
/** control -> client, type "account.token.result" (same id): when the token stops being good (ms since the epoch). */
export type AccountTokenResult = { ok: true; expiresAt: number } | { error: string };

/** Free-tier Zero Data Retention trial: a signed-in user gets `limit` ZDR prompts before choosing shared-data or paid ZDR. */
export interface ZdrTrial {
  readonly limit: number;
  readonly used: number;
  readonly remaining: number;
}

/**
 * `GET /v1/model-route/included`: what the caller's cmux plan includes, as the cmux platform answers it
 * (`GET /v1/inference/included`), or `unavailable` when this control plane has no included upstream or no fresh
 * account token for the caller.
 */
export type IncludedModels =
  | {
      state: "off" | "none" | "included";
      plan: string | null;
      plan_label: string | null;
      /**
       * `zdr`: a zero data retention route serves the model here; absent on a router that does not say (then only
       * `default_model` is known to be). `via`: the one provider that serves it, as people read it, when it is not
       * the model's own maker. `efforts`: the reasoning levels a picker offers for it, lowest first (`none`: no
       * reasoning), with `default_effort` the one a call that names none runs at; absent for a model with none.
       */
      models: { id: string; name: string; zdr?: boolean; via?: string; efforts?: string[]; default_effort?: string }[];
      monthly_usd: number;
      daily_usd: number;
      used_usd: number;
      used_today_usd: number;
      monthly_credits: number;
      daily_credits: number;
      used_credits: number;
      used_today_credits: number;
      resets_at: number | null;
      /** The model a chat with no model login starts on, where the router says one (Particle-1 on its zero data retention key). */
      default_model?: string;
      /**
       * Present only while this deployment's zero data retention route runs on a key that is not a zero data
       * retention one (a development state): what is called zero data retention there is not, yet.
       */
      zdr_key?: "temporary_shared";
      /** Free-tier 5-prompt ZDR trial allowance, when applicable. */
      readonly zdr_trial?: ZdrTrial;
    }
  | { state: "unavailable"; reason: "not_configured" | "signed_out" | "upstream" };

/**
 * The data tiers of included models (cmux platform `GET` and `PUT /v1/inference/retention`). Zero data retention is the
 * default. The other tier runs on providers that may retain and use prompts and outputs (`providers`, as people read
 * them): only for a person who agreed, in a shared team only once an admin turned it on, never billed, and inside a
 * quota of its own (`quota`: USD at the model's list price over a rolling 5 hours, 7 days and the UTC month).
 * `overage`: billing past the zero-data-retention allowance, under the person's own cap. Nothing is unlimited.
 */
export type InferenceQuota = { kind: "five_hours" | "week" | "month"; used_usd: number; limit_usd: number; resets_at: number | null };
export type InferenceRetention = {
  available: boolean;
  providers: string[];
  models: { id: string; name: string }[];
  consented_at: number | null;
  team_required: boolean;
  team_enabled: boolean;
  can_manage_team: boolean;
  active: boolean;
  quota: InferenceQuota[];
  /** The person's own zero-data-retention quota, the same three windows; empty on a router that counts per team only. */
  zdr_quota?: InferenceQuota[];
  /**
   * The shared-data tier is free for everyone signed in (the free tier, cmux issue
   * https://github.com/manaflow-ai/cmux/issues/74496): there is no multiple, and zero data retention is paid.
   */
  free?: boolean;
  /** How many times the zero-data-retention quota the retained tier gives, or null when not offered. */
  retained_multiplier?: number | null;
  /** About how many agent prompts a month each tier's quota is. */
  estimated_prompts?: { zdr: number | null; retained: number | null };
  /** Free-tier 5-prompt ZDR trial allowance, when applicable. */
  readonly zdr_trial?: ZdrTrial;
  overage: { available: boolean; cap_usd: number; default_cap_usd: number; max_cap_usd: number; used_usd: number; resets_at: number | null };
};
/**
 * `PUT /v1/model-route/retention`: `consent` is the person's own agreement (true) or revocation (false, from the next
 * model call); `team_enabled` an owner's or admin's switch for a shared team; `overage_cap_usd` the person's cap for
 * a UTC month (null: the plan's default). A client sends `consent: true` only on the person's own press.
 */
export type InferenceRetentionChange = { consent?: boolean; team_enabled?: boolean; overage_cap_usd?: number | null };
/**
 * `GET /v1/model-route/inference`: the included models and both tiers in one answer. `tier` is the one a call for a
 * retained-only model would use now (`retained` only while `retention.active`).
 */
export type InferenceStatus =
  | { state: "unavailable"; reason: "not_configured" | "signed_out" | "upstream" }
  | {
      state: "off" | "none" | "included";
      tier: "zdr" | "retained";
      /**
       * What a chat with no model login of its own runs: the agent, the model the control plane sends its calls to,
       * that model's tier, and whether the person must agree first (a client asks once, then starts the chat).
       */
      default: { agent: string; model: string; tier: "zdr" | "retained"; consent_needed: boolean };
      /**
       * What a picker lists for a Cloud chat, in this order, above the person's own logins: each entry is ready to
       * use with nothing set up. `name` and `provider` are what people read (never the agent that runs it);
       * `preselect` is `no_login` on the first entry: the default only for a person with no model login of their own.
       * An entry's `tier` is its own: `retained` is a model only shared-data mode serves (the person agrees first).
       */
      offer: {
        id: string;
        agent: string;
        model: string;
        name: string;
        provider: string;
        tier: "zdr" | "retained";
        rank: number;
        preselect?: "no_login";
        /**
         * The model's reasoning levels, lowest first (`none`: no reasoning), and the one it runs at when none is
         * picked. The agent that runs it offers no levels for a model it does not know, so a client lists these and
         * sends its pick as the thread's `effort`: the route names it on every call of the thread
         * (MODEL_ROUTE_EFFORT_HEADER). Absent for a model with no levels.
         */
        efforts?: string[];
        default_effort?: string;
      }[];
      included: Exclude<IncludedModels, { state: "unavailable" }>;
      retention: InferenceRetention | null;
      /** Free-tier 5-prompt ZDR trial allowance, when applicable. */
      readonly zdr_trial?: ZdrTrial;
    };
/**
 * A caller with no live connection (a CLI) hands its cmux account token on these three routes in this header; it is
 * kept as `account.token` is. Only a token minted as the account, never a fixed API token.
 *
 * PUT /v1/model-route/account takes the same header and only keeps the token (AccountTokenResult): a command sends
 * it before a chat's start or prompt, so the chat's model calls reach the router as the person.
 */
/**
 * The reasoning level of an included model's call, said by the route to the cmux model router on the thread's
 * behalf: the thread's `effort`, or `default` when none was picked. It wins over what the agent's request says.
 */
export const MODEL_ROUTE_EFFORT_HEADER = "x-cmux-effort";

export const MODEL_ROUTE_ACCOUNT_HEADER = "x-cmux-account-token";

/**
 * The `code` of a thread's `error` event when the cmux model router refused an included call (features/model-route/
 * tiers.ts): a quota is used (`details.tier`, `resets_at`), the person's spend cap is reached, or the model needs the
 * person's agreement first (`details.reason`: `consent` or `team`). The turn is ended.
 *
 * `cloud_inference_unavailable` is none of the person's limits: no provider could take the call now (a provider is
 * down or full, or cmux's own balance with it ran out). `details.retryable` is true; the same message sent again in a
 * few minutes passes, and a chat on the person's own login is not affected.
 */
export const INFERENCE_LIMIT_CODE = "cloud_inference_limit";
export const INFERENCE_SPEND_CAP_CODE = "cloud_spend_cap";
export const INFERENCE_CONSENT_CODE = "cloud_inference_consent_needed";
export const INFERENCE_UNAVAILABLE_CODE = "cloud_inference_unavailable";
export const INFERENCE_UNAVAILABLE_MESSAGE = "Included models are briefly unavailable — use your own login or try again later.";
export const INFERENCE_MACOS_REQUIRED_CODE = "cloud_inference_macos_required";
export const INFERENCE_MACOS_REQUIRED_MESSAGE = "Free models and the ZDR trial require the cmux macOS app.";
export const INFERENCE_REFUSAL_CODES = [
  INFERENCE_LIMIT_CODE,
  INFERENCE_SPEND_CAP_CODE,
  INFERENCE_CONSENT_CODE,
  INFERENCE_UNAVAILABLE_CODE,
  INFERENCE_MACOS_REQUIRED_CODE,
] as const;

/** Structured details attached to an included-inference refusal event. */
export interface InferenceRefusalDetails {
  readonly reason?: string;
  readonly tier?: "zdr" | "retained";
  readonly scope?: "person" | "team";
  readonly window_hours?: number;
  readonly resets_at?: number;
  readonly limit_usd?: number;
  readonly included_usd?: number;
  readonly cap_usd?: number;
  readonly spent_usd?: number;
  readonly retryable?: boolean;
  readonly zdr_trial_used?: number;
  readonly zdr_trial_limit?: number;
  readonly zdr_trial_exhausted?: boolean;
  readonly [key: string]: string | number | boolean | undefined;
}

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
  /** Whose credential paid: the platform's key, the person's own login, or their cmux plan's included models. */
  credential: "platform" | "own" | "included";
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

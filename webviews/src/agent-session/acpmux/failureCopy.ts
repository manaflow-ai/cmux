import {
  isAccountLimit as isUpstreamAccountLimit,
  isCapacity as isUpstreamCapacity,
} from "../../../../web/services/upstreamError";
import { agentKey } from "../shared/agentKey";
import { currentLanguage, type Translate } from "./i18n";
import { resetTime } from "./usageLimits";

/// Why a turn failed, as the user can act on it (ROUTES R0, cx-w10a). A proxy 401, a bad API key, an auth-mentioning rate limit and the CLI's expired login need different fixes; only `subscription-login` asks to sign in.
export type FailureKind =
  | "trust-pending"
  | "trust-untrusted"
  | "no-team-account"
  | "needs-credits"
  | "team-cap"
  | "needs-mac"
  | "login-ended"
  | "no-credit"
  | "model-not-found"
  | "no-supergrok-access"
  | "cloud-auth-expired"
  | "usage-limit"
  | "account-disabled"
  | "rate-limited"
  | "gateway-stalled"
  | "unreachable"
  | "invalid-key"
  | "subscription-login"
  | "proxy-auth"
  | "auth"
  | "disk-full"
  | "context-full"
  | "codex-config"
  | "tailscale"
  | "agent-exited"
  | "spawn-failed"
  | "other";

/// Who served the turn: the harness profile's display name and id (`claude`, `claude-sr`, ...).
export type FailureRoute = {
  name?: string;
  harness?: string;
  hostKind?: "local" | "cloud";
  host?: string;
  /// A Cloud team machine started with no personal Claude login (handshake `cloudTeamMachine`: CloudHarnessLoginDecision skipped it as `guest-not-owner`, guest `team`).
  teamMachine?: boolean;
  /// The chat agent's `AWS_PROFILE`, when the host knows it; an expired SSO sign-in names it in `aws sso login --profile`.
  awsProfile?: string;
  /// A Cloud chat whose machine's acpmux lacks in-card sign-in (older, no `agent-login-v1`): Sign in again runs the agent's login in a terminal there (`terminalSignIn` in cloudAgentLogin.ts), and the sentence says why.
  terminalSignIn?: boolean;
};

/// CodeRouter's 403 `no_account_configured` on a team Cloud machine with no account for the agent (web/services/coderouter/noAccountMessage.ts). Codex shows only `error.message`, so its fixed opening is the signal; the second form is the server's older text. Waiting or signing in cannot help: a team account must be added with the `cr add <agent>` the refusal names.
const NO_TEAM_ACCOUNT = /needs a team account on this machine|account is shared with this Cloud machine's team/i;
const ADD_COMMAND = /\bcr add (?:codex|claude|opencode)\b/;
/// The cmux model router refused for want of credits or a plan (backend inference/route.ts: 402 `inference.plan_required` or `credits.insufficient`). The Messages endpoint passes only message text, so the router's two sentences or its codes are the signal; other mentions of cmux credits are not.
const NEEDS_CREDITS =
  /AI models need cmux credits, your own API key, or a paid plan|Not enough cmux credits for this call|\binference\.plan_required\b|\bcredits\.insufficient\b/i;
/// The router refused because the team hit its billing-period spending cap (backend inference/route.ts: 402 `team.cap_reached`, typed `insufficient_quota`; cmux#39915). Waiting or own credit cannot help: an admin raises the cap, or the person uses a model on their own account. Goes before every quota and credit rule.
/// A Cloud chat on the owner's Mac-only credential, on a machine that resumed without it: acpmux refuses the start with these words (`hub/credentials.rs` `NEEDS_MAC_TEXT`, errorKind `credentials.needs_mac`) instead of the harness's "Not logged in".
const NEEDS_MAC = /needs the Mac to sign in: open cmux/i;
const TEAM_CAP = /\bteam\.cap_reached\b|team reached its (?:spending|monthly usage) cap/i;
/// acpmux runs in a macOS login that ended (a log out or a WindowServer crash): its agents cannot read
/// the keychain or the user's preferences, so Claude says "Not logged in" and Codex "Failed to
/// synchronize managed preferences". acpmux types a failed turn `daemon.login_session_ended`; an unstarted
/// turn and a cold start carry no code, only these words, so keep them in step with the daemon's
/// message (`recovery.rs`). A sign-in, a Retry or another model fails the same way: only a new acpmux helps.
const LOGIN_ENDED = /runs in a macOS login that ended/i;
/// The chat's own API-key account has no credit: Anthropic's "credit balance is too low", OpenAI's `insufficient_quota` and `billing_hard_limit_reached`, a gateway's "insufficient credits". Waiting does not help, and OpenAI sends a 429, so this goes before the rate check (saysRateLimited).
const NO_CREDIT =
  /credit balance (?:is )?too low|billing[ _-]hard[ _-]limit|exceeded your current quota|\binsufficient credits?\b|insufficient balance|no resource package|\b1113\b|payment required/i;
/// An agent that does not offer the model it was asked for: Antigravity's `agy acp` answers
/// `session/set_model` with "Unknown model ID: gemini-4-neon" when its sign-in lacks the model, and
/// acpmux fails the chat's start with it (cmux#68789). Its card read "Antigravity couldn't start."
const UNKNOWN_MODEL = /\bunknown model(?: id)?\b|\bunrecognized[_ ]model\b/i;
const MODEL_ACCESS =
  /(?:no|does not have|do not have) access to (?:the )?model|model.*does not exist or you do not have access/i;
/// `insufficient_quota` alone is weaker: the router types its own rate limits with it (429 `free.rate`, "wait a moment", backend inference/free.ts; a team's `inference.daily_limit`). It counts only with no router code or rate words beside it.
const INSUFFICIENT_QUOTA = /insufficient[ _-]quota/i;
const ROUTER_LIMIT = /too many requests|rate.?limit|wait a moment/i;
/// The router's own refusal codes (backend inference/): `free.*`, `inference.*`, `budget.*`, `usage.*` (e.g. `free.rate`, `inference.daily_limit`, `budget.exhausted`, `usage.included_reached`). Never `no-credit`, whatever status or type comes with them. Matched by form so new codes need no edit (failureCopy.test.ts reads them from the backend), and only as a whole dotted token, never part of a hostname (`inference.baseten.co`).
const ROUTER_CODE = /(?<![\w./:-])(?:free|inference|budget|usage)\.[a-z_]+(?![\w./-])/i;
/// Bedrock or Vertex provider credentials expired or refused: AWS `ExpiredToken`, `ExpiredTokenException`, `UnrecognizedClientException`, "security token included in the request is expired", "Could not load credentials", an expired SSO session; Google's "Reauthentication is needed", "Could not load the default credentials", or `invalid_grant`/`invalid_rapt` naming application default credentials or Vertex. The way out is the provider's login, not the agent's.
const AWS_AUTH_EXPIRED =
  /\bExpiredToken(?:Exception)?\b|\bUnrecognizedClientException\b|security token included in the request is (?:expired|invalid)|could not load credentials|\bSSO session\b.{0,60}\bexpired\b|token has expired and refresh failed/i;
/// `aws sso login` fixes only SSO; static keys fail with the same exceptions.
const AWS_SSO = /\bSSO\b|token has expired and refresh failed/i;
/// The profile an error names (`--profile work`, `profile: work`, `profile "work"`), not words after "this profile". The whole value is taken and validated as one: `"work/admin"` is no name, not `work`. An invalid name never reaches a command.
const AWS_PROFILE_NAMED = /(?:--profile\s+|\bprofile\s*[:=]\s*["']?|\bprofile\s+["'])([^\s"'`,;()]+)/i;
const AWS_PROFILE_NAME = /^[A-Za-z0-9_.-]{1,64}$/;
const ADC_AUTH_EXPIRED = /reauthentication is needed|could not load the default credentials/i;
/// A bare `invalid_grant` is the agent's own OAuth refresh (SUBSCRIPTION), Gemini's via google-auth-library too; application default credentials or Vertex must be named.
const ADC_REFRESH = /\binvalid_(?:grant|rapt)\b/i;
const ADC_WORDS = /application[ _-]default|aiplatform\.googleapis|\bvertex\b|CLAUDE_CODE_USE_VERTEX|gcloud auth/i;
/// The conversation outgrew the model's context window: Claude's "Prompt is too long", OpenAI's
/// `context_length_exceeded` and "maximum context length", Codex's "exceeds the context window".
/// Sending the same prompt into the same history fails the same way, so its way out is Compact
/// (Leo's sustained chats hit it by definition). Not "too many tokens", which is a per-minute limit.
const CONTEXT_FULL =
  /prompt is too long|input is too long|context[ _-]?length[ _-]?exceeded|maximum context length|exceeds? (?:the )?(?:model's )?(?:maximum )?context(?: window| length| limit)?|context (?:window|limit) (?:is )?(?:full|exceeded)/i;
/// Capacity (503, 529, overloaded, "no non-exhausted", "at its call limit") and rate limits (429, too many requests) use the shared vocabulary (web/services/upstreamError.ts, port of the cmux-upstream-error crate), so the card reads strings like acpmux, OptChat and CodeRouter. RATE_WORDS is this card's wider net.
const RATE_WORDS = /rate.?limit|usage limit|quota|service unavailable/i;
function saysRateLimited(message: string): boolean {
  return isUpstreamCapacity(message) || isUpstreamAccountLimit(message) || RATE_WORDS.test(message);
}

/// The sr2 gateway hit its own first-byte deadline before calling the model (subrouter `first_byte_deadline.go`: "subrouter gateway had no response within 1m0s (before the upstream call); retry"). It is a 503 `overloaded_error`, so the card wrongly said "rate limited or out of capacity" while the gateway was stuck (cmux#57823: failover moves queued behind one lock). The wait time is the capture.
const GATEWAY_STALLED = /gateway had no response within (\d[\dhms.]*)\s*\(before the upstream call\)/i;
const UNREACHABLE =
  /ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EAI_AGAIN|ECONNRESET|EHOSTUNREACH|fetch failed|socket hang up|connection (?:refused|reset|closed|error)|could not (?:connect|resolve)|network (?:error|issue|is unreachable)|\bunreachable\b|timed out|model route isn't answering/i;
/// Connection-drop words acpmux retries itself (`hub/turn_errors.rs` `says_connection_dropped`) that UNREACHABLE lacks; Codex's commonest is "stream disconnected before completion: error sending request for url" (cmuxterm-hq#4879, finding 10). As in acpmux (`is_transport_error`), they count only with no sign-in or key named. Not "broken pipe": an agent that quit.
const DROPPED =
  /stream disconnected|error sending request|connection (?:aborted|lost)|upstream connect error|premature close|other side closed|gateway timeout/i;
/// A key the provider no longer accepts, expired included (OpenCode Go: "This API key has expired … Signing in again will not renew this key", `api_key_expired`): a new key fixes it, a sign-in does not.
const INVALID_KEY =
  /invalid[ _-]?(?:x-)?api[ _-]?key|incorrect api key|api key (?:is )?(?:missing|not set|not found|invalid)|no api key|(?:ANTHROPIC|OPENAI)_API_KEY|api[ _-]?key (?:has |is )?(?:expired|revoked)|expired api[ _-]?key|api_key_expired/i;
const SUBSCRIPTION =
  /not logged in|login required|please (?:run )?\/login|(?:claude|codex) (?:auth )?login|oauth token (?:has )?expired|session (?:has )?expired|refresh token|invalid_grant|invalid_rapt|sign(?:ed)? ?in again/i;
const AUTH = /\b40[13]\b|unauthori[sz]ed|forbidden|authenticat|\boauth\b/i;
/// The agent's own OAuth refresh was refused (`invalid_grant`, `invalid_rapt`): its own sign-in fixes it, whatever host the message names.
const OAUTH_REFRESH = /\binvalid_(?:grant|rapt)\b/i;
const MISSING_CREDENTIAL =
  /(?:provider )?credentials? (?:is |are )?(?:missing|not configured|not set)|no provider credentials?/i;
/// A Cloud agent with no credential at all, not a refused one (cmux#57418): Claude Code's "Not logged in · Please run /login", acpmux's "has no model route" / "is not signed in here". The card says missing, not "rejected"; the kind is unchanged.
const NO_CREDENTIAL = /not logged in|has no model route|not signed in here/i;
/// acpmux's words for a Cloud chat whose Mac sign-in was lost on acpmux restart (`claude_auth::lost_credential_text`, cmux#57418): the real cause, not "missing".
const LOST_CREDENTIAL = /lost the \S+ sign-in your Mac sent/i;
const EXPIRED_CREDENTIAL =
  /(?:credential|token|session).{0,24}(?:expired|revoked)|(?:expired|revoked).{0,24}(?:credential|token|session)/i;
/// A full disk, here or on the chat's machine. Goes before every other kind, since what it broke (write, socket, agent) reads as that kind too.
const DISK_FULL = /ENOSPC|no space left on device|disk (?:is )?full|out of disk space|disk quota exceeded|EDQUOT/i;
/// A chat on another machine its tailnet no longer reaches: names the tailnet and a sign it did not connect. A tailnet host that answered (401, 529) is that answer, not Tailscale, even if the body says "logged out" (`ANSWERED`).
const TAILSCALE = /tailscale|tailnet|\.ts\.net\b/i;
/// URLs and tailnet host names with paths and ports; their words are not a host's answer. They end at a quote, bracket or comma, so a serialized next field (`"status":401`) stays.
const ADDRESSES = /https?:\/\/[^\s"'<>()[\]{},]+|[^\s"'<>()[\]{},:/]+\.ts\.net[^\s"'<>()[\]{},]*/gi;
/// An HTTP refusal: a status or reason phrase. Not "oauth" or "authentication", which name the attempt ("OAuth token refresh failed: … i/o timeout"), not a reply.
const ANSWERED = /\b40[13]\b|unauthori[sz]ed|forbidden/i;
/// The connection itself failed, so no host answered, whatever else the message says.
const DIAL_FAILED = /dial tcp|i\/o timeout|no route to host|connection refused|ECONNREFUSED|EHOSTUNREACH|ETIMEDOUT/i;
const TAILNET_DOWN = /not connected|logged out|needs login|is (?:down|stopped|offline)|no route/i;
/// The agent's process ended mid-turn (acpmux's "agent process closed", a signal, a broken pipe).
const AGENT_EXITED =
  /agent process (?:closed|exited|died|ended)|(?:agent|process) exited (?:unexpectedly|with)|exited with (?:code|status|signal)|terminated by signal|\bSIG(?:KILL|TERM|SEGV|ABRT|BUS)\b|broken pipe|\bEPIPE\b/i;
/// The agent never started (command missing, spawn refused). A tool's stderr can say the same ("pnpm: command not found"), so it counts only when nothing says the agent ran and quit; acpmux's typed `spawn.failed` names a failed start either way.
const SPAWN_FAILED =
  /failed to (?:spawn|start|launch)|could not (?:spawn|start|launch)|\bspawn\b.*\bENOENT\b|command not found/i;
/// acpmux's typed `errorCode` reasons, mapped by their words to the kind the text would give, when the text says less.
const TYPED: readonly [RegExp, FailureKind][] = [
  // First and exact, so no looser entry below takes it.
  [/^daemon\.login_session_ended$/, "login-ended"],
  [/^model_not_found$/, "model-not-found"],
  [/^subscription\.no_supergrok_access$/, "no-supergrok-access"],
  // acpmux's account kinds (recovery.rs `usage.limit`, `account.disabled`; cmux#55066).
  [/^usage\.limit$/i, "usage-limit"],
  [/^account\.disabled$/i, "account-disabled"],
  // The router's own codes, when they reach the turn typed.
  [/inference\.plan_required|credits\.insufficient/i, "needs-credits"],
  [/insufficient[_.-]?quota|billing|credit/i, "no-credit"],
  [/context|too[_.-]?long/i, "context-full"],
  [/disk|no[_.-]?space|enospc/i, "disk-full"],
  [/tailscale|tailnet/i, "tailscale"],
  [/peer|unreachable|connect|network/i, "unreachable"],
  [/spawn|start/i, "spawn-failed"],
  [/exit|closed|crash|died/i, "agent-exited"],
  [/rate|quota|capacity/i, "rate-limited"],
];
/// Codex refused its own settings for the turn: its app-server loads the thread's config again before
/// every model request (workspace routing on a ChatGPT login) and, when that load fails, says only
/// "failed to load workspace requirements: <reason>" and stops after its retries. The reason is a bare
/// io error kind ("invalid input parameter": a `[permissions]` profile with no `default_permissions`,
/// which cmux-codex-acp sent for every thread until it set one) or "invalid configuration at PATH:LINE:COL".
/// Another model or a sign-in does not help; the file does.
/// A config.toml that does not parse fails Codex's start (app-server, before any thread) with
/// "failed to load configuration: PATH:LINE:COL: <toml error>" (Codex parity dogfood, 2026-11-20).
const CODEX_CONFIG = /failed to (?:re)?load workspace requirements|failed to load configuration: \S/i;
/// The path may hold spaces; it ends at the first `:LINE:COLUMN` that ends a word or meets the error's own colon.
const CODEX_CONFIG_AT = /(?:invalid configuration at|failed to load configuration:) (.+?):\d+:\d+(?=:|\s|$)/i;
/// The agent's account used up a usage limit that resets later (cmux#55066): Claude Code's "You've hit your weekly limit · resets Nov 27, 7am (UTC)" and "Claude AI usage limit reached|1764000000", Codex's "You've hit your usage limit. … try again at 6:43 PM." Retrying fails until the reset; another agent or account works now. acpmux types these `usage.limit` (usage_limit.rs); this reads older machines' untyped text. Never the router's own codes.
const USAGE_LIMIT =
  /hit your (?:(?:[\w-]+ ){0,2}(?:usage|weekly|session|daily|monthly|5-hour|five-hour|opus|sonnet|fable) )?limit\b|(?:usage|weekly|session) limit reached|reached your (?:weekly|session|usage) limit|out of extra usage/i;
/// The provider turned the account off: "This organization has been disabled.", suspended or banned. Waiting does not help; another agent or account does.
const ACCOUNT_DISABLED = /\b(?:organization|account) (?:has been|is|was) (?:disabled|suspended|banned|deactivated)\b/i;
/// A used-up limit's reset in words: after "resets" (Claude Code) or "try again at/in" (Codex), to the sentence end, without an unopened bracket.
const RESET_WORDS = /\b(?:resets|reset at|try again (?:at|in|after))\s+([^\n|"`]+)/i;

const FAILURE_WS_RE = /\s/;
const SETUP_TOKEN_RE = /\bsetup[- ]token\b/i;
const OAUTH_TOKEN_REJECTED_RE = /\boauth token (?:has been |has |is )?(?:expired|revoked|invalid)\b/i;
const TRUST_PENDING_RE = /\btrust\.pending\b/i;
const TRUST_UNTRUSTED_RE = /\btrust\.untrusted\b/i;
const MODEL_NOT_FOUND_RE = /model[_ ]not[_ ]found/i;

const EXACT_TYPED: Record<string, FailureKind> = {
  "daemon.login_session_ended": "login-ended",
  model_not_found: "model-not-found",
  "subscription.no_supergrok_access": "no-supergrok-access",
};

function typedFailureKind(code: string): FailureKind | undefined {
  const exact = Object.hasOwn(EXACT_TYPED, code) ? EXACT_TYPED[code] : undefined;
  if (exact) return exact;
  if (code.length === 11 || code.length === 16) {
    const lower = code.toLowerCase();
    if (lower === "usage.limit") return "usage-limit";
    if (lower === "account.disabled") return "account-disabled";
  }
  for (let i = 5; i < TYPED.length; i += 1) {
    const entry = TYPED[i]!;
    if (entry[0].test(code)) return entry[1];
  }
  return undefined;
}

function isFailureWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || FAILURE_WS_RE.test(text[index]!);
}

function harnessLeaf(harness: string | undefined, fallback: string): string {
  if (!harness) return fallback;
  const slash = harness.lastIndexOf("/");
  return slash < 0 ? harness : harness.slice(slash + 1);
}

/// The reset `message` states in words ("Nov 27, 7am (UTC)", "6:43 PM", "in 3h"), or undefined.
export function limitResetWords(message: string | undefined): string | undefined {
  const found = message ? RESET_WORDS.exec(message)?.[1] : undefined;
  if (!found) return undefined;
  let depth = 0;
  let end = found.length;
  for (let i = 0; i < end; i += 1) {
    const c = found.charCodeAt(i);
    if (c === 40 /* ( */) depth += 1;
    else if (c === 41 /* ) */) {
      if (depth === 0) {
        end = i;
        break;
      }
      depth -= 1;
    } else if (c === 46 /* . */ && depth === 0 && i + 1 < end && found.charCodeAt(i + 1) === 32) {
      end = i;
      break;
    }
  }
  let start = 0;
  while (start < end && isFailureWsAt(found, start)) start += 1;
  while (end > start && isFailureWsAt(found, end - 1)) end -= 1;
  while (end > start) {
    const c = found.charCodeAt(end - 1);
    if (c === 46 /* . */ || c === 44 /* , */ || c === 59 /* ; */) end -= 1;
    else break;
  }
  while (end > start && isFailureWsAt(found, end - 1)) end -= 1;
  const outLen = end - start;
  return outLen > 0 && outLen <= 80 ? found.slice(start, end) : undefined;
}

/// When a used-up limit resets, if stated as a time: Claude Code's "Claude AI usage limit reached|1764000000" (epoch seconds) or a JSON `resets_at` / `resetsAt` (ISO or epoch seconds). A wait like "in 3h" gives no time to show.
const RESET_EPOCH = /limit reached\|(\d{10})\b/i;
const RESET_FIELD = /"resets?_?[aA]t"\s*:\s*(?:"([^"]+)"|(\d{10}))/;

/// The reset time (epoch seconds) a rate-limited `message` names, or undefined.
export function limitResetsAt(message: string | undefined): number | undefined {
  if (!message) return undefined;
  let seconds = Number.NaN;
  if (message.includes("|")) {
    const epoch = RESET_EPOCH.exec(message)?.[1];
    if (epoch) seconds = Number(epoch);
  }
  if (Number.isNaN(seconds) && message.includes('"')) {
    const field = RESET_FIELD.exec(message);
    if (field) {
      if (field[2]) seconds = Number(field[2]);
      else if (field[1]) seconds = Date.parse(field[1]) / 1000;
    }
  }
  return Number.isFinite(seconds) && seconds > 0 ? Math.floor(seconds) : undefined;
}

const URL_HOST = /https?:\/\/([^\s/'")\]]+)/i;
const STATUS = /\b([45]\d\d)\b/;
/// Harness profiles that reach their provider through a proxy acpmux knows by name.
const PROXY_PROFILES: Record<string, string> = { "claude-sr": "subrouter", "claude-cr": "CodeRouter" };
const PROVIDER_HOSTS = /(?:^|\.)(?:anthropic\.com|openai\.com|chatgpt\.com|claude\.ai)(?::\d+)?$/i;

/// True for any failure the old copy called "sign-in expired" (for callers needing only the flag).
export function isAuthenticationFailure(message: string | undefined): boolean {
  const kind = failureKind(message);
  return kind === "subscription-login" || kind === "auth";
}

export function cloudClaudeTokenRejected(message?: string, route?: FailureRoute, code?: string): boolean {
  if (route?.hostKind !== "cloud" || route.teamMachine || agentKey(harnessLeaf(route.harness, "")) !== "claude") {
    return false;
  }
  if (code === "claude_cloud_token_rejected") return true;
  if (!message) return false;
  // Older Cloud daemons keep the provider's OAuth rejection in their explanation.
  return (
    SETUP_TOKEN_RE.test(message) &&
    OAUTH_TOKEN_REJECTED_RE.test(message) &&
    !UNREACHABLE.test(message) &&
    !saysRateLimited(message)
  );
}

/// A Claude sign-in failure on a team Cloud machine (`route.teamMachine`): cmux passes no personal login to a shared machine, and a login transfer refuses ("Personal credentials can only be transferred to a Cloud machine you own"). The card says so and offers Switch model and Use an API key.
export function isTeamMachineSignIn(kind: FailureKind, route?: FailureRoute): boolean {
  return (
    route?.hostKind === "cloud" &&
    route.teamMachine === true &&
    (kind === "auth" || kind === "subscription-login") &&
    agentKey(harnessLeaf(route.harness, "claude")) === "claude"
  );
}

/// The proxy or endpoint a failure names: a non-provider host in the message, else the profile's known proxy. Undefined for a direct route.
export function failureVia(message: string | undefined, route?: FailureRoute): string | undefined {
  const host = message && message.includes("://") ? URL_HOST.exec(message)?.[1] : undefined;
  if (host && !PROVIDER_HOSTS.test(host)) return host;
  return route?.harness ? PROXY_PROFILES[route.harness] : undefined;
}

function failureKindCore(
  message: string | undefined,
  route: FailureRoute | undefined,
  code: string | undefined,
  skipCloudTokenCheck: boolean,
): FailureKind {
  const lower = message ? message.toLowerCase() : "";
  if ((lower.includes("team") && TEAM_CAP.test(lower)) || (code && TEAM_CAP.test(code))) return "team-cap";
  // Before every sign-in kind: no sign-in helps; the owner's Mac sends it.
  if (lower.includes("mac") && NEEDS_MAC.test(lower)) return "needs-mac";
  // Before every sign-in kind: the agent's own words under it say "Not logged in".
  if (lower.includes("login") && LOGIN_ENDED.test(lower)) return "login-ended";
  if (!skipCloudTokenCheck && cloudClaudeTokenRejected(message, route, code)) return "auth";
  const typed = code ? typedFailureKind(code) : undefined;
  // The router types its own limits `insufficient_quota` too: its code in the text makes it a limit.
  if (typed === "no-credit" && message && message.includes(".") && ROUTER_CODE.test(lower)) return "rate-limited";
  if (typed) return typed;
  if (!message) return "other";
  const hasDot = lower.includes(".");
  if (hasDot && lower.includes("trust.")) {
    if (TRUST_PENDING_RE.test(lower)) return "trust-pending";
    if (TRUST_UNTRUSTED_RE.test(lower)) return "trust-untrusted";
  }
  // Before capacity and sign-in: waiting, another model or a sign-in fixes nothing.
  if (lower.includes("team") && NO_TEAM_ACCOUNT.test(lower) && ADD_COMMAND.test(message)) return "no-team-account";
  // Before capacity and keys: the router's words name an API key and its 402 reads as quota.
  if ((lower.includes("credit") || lower.includes("plan_required")) && NEEDS_CREDITS.test(lower))
    return "needs-credits";
  if (
    (lower.includes("disk") || lower.includes("space") || lower.includes("enospc") || lower.includes("edquot")) &&
    DISK_FULL.test(lower)
  )
    return "disk-full";
  // Before capacity: a refused request's body can name the quota it was measured against.
  if ((lower.includes("context") || lower.includes("too long")) && CONTEXT_FULL.test(lower)) return "context-full";
  let routerCodeChecked: boolean | undefined;
  const isRouterCode = () => (routerCodeChecked ??= hasDot && ROUTER_CODE.test(lower));
  // Before capacity: OpenAI's out-of-credit answer is a 429 naming a quota.
  if (
    (lower.includes("credit") ||
      lower.includes("quota") ||
      lower.includes("billing") ||
      lower.includes("balance") ||
      lower.includes("resource package") ||
      lower.includes("1113") ||
      lower.includes("payment")) &&
    (NO_CREDIT.test(lower) || (INSUFFICIENT_QUOTA.test(lower) && !ROUTER_LIMIT.test(lower))) &&
    !isRouterCode()
  )
    return "no-credit";
  // Before capacity: an account out of usage until a reset, or turned off, is no momentary limit.
  if ((lower.includes("organization") || lower.includes("account")) && ACCOUNT_DISABLED.test(lower) && !isRouterCode())
    return "account-disabled";
  if ((lower.includes("limit") || lower.includes("usage")) && USAGE_LIMIT.test(lower) && !isRouterCode())
    return "usage-limit";
  if (
    (lower.includes("token") ||
      lower.includes("credential") ||
      lower.includes("invalid_") ||
      lower.includes("reauthentication") ||
      lower.includes("sso session") ||
      lower.includes("unrecognizedclientexception")) &&
    cloudSignIn(message)
  )
    return "cloud-auth-expired";
  // Before capacity: the gateway's own deadline is a 503 `overloaded_error`, not a model refusal.
  if (lower.includes("gateway") && GATEWAY_STALLED.test(lower)) return "gateway-stalled";
  // Capacity and network first: their messages often mention auth or keys in passing.
  if (
    lower.includes("model") &&
    (MODEL_NOT_FOUND_RE.test(lower) || MODEL_ACCESS.test(lower) || UNKNOWN_MODEL.test(lower))
  )
    return "model-not-found";
  if (saysRateLimited(message)) return "rate-limited";
  // Connection words count only outside addresses: a URL's path or query (`…/oauth/token`,
  // `?error=ETIMEDOUT`) names what was asked.
  const hasProto = lower.includes("://");
  const hasTsNet = hasDot && lower.includes(".ts.net");
  const words = hasProto || hasTsNet ? message.replace(ADDRESSES, " ") : message;
  const wordsLower = words === message ? lower : words.toLowerCase();
  // An HTTP refusal means a host answered, so the tailnet reached it; a failed dial outranks it.
  let unreachableChecked: boolean | undefined;
  if ((hasTsNet || lower.includes("tail")) && TAILSCALE.test(lower)) {
    const dialFailed = DIAL_FAILED.test(wordsLower);
    const answered = !dialFailed && ANSWERED.test(wordsLower);
    if (!answered) {
      if (dialFailed) return "tailscale";
      unreachableChecked = UNREACHABLE.test(wordsLower);
      if (unreachableChecked || TAILNET_DOWN.test(wordsLower)) return "tailscale";
    }
  }
  if (unreachableChecked === undefined ? UNREACHABLE.test(wordsLower) : unreachableChecked) return "unreachable";
  const dropped = DROPPED.test(wordsLower);
  const codexConfig = !dropped && lower.includes("workspace requirements") && CODEX_CONFIG.test(lower);
  if (dropped || codexConfig) {
    const signIn =
      (wordsLower.includes("api") && INVALID_KEY.test(wordsLower)) ||
      SUBSCRIPTION.test(wordsLower) ||
      AUTH.test(wordsLower) ||
      (wordsLower.includes("credential") && MISSING_CREDENTIAL.test(wordsLower)) ||
      ((wordsLower.includes("expired") || wordsLower.includes("revoked")) && EXPIRED_CREDENTIAL.test(wordsLower));
    // After the network: a timed-out cloud config bundle is a connection, not the file.
    if (!signIn) return dropped ? "unreachable" : "codex-config";
  }
  let viaCached: string | undefined | null = null;
  const getVia = () => (viaCached === null ? (viaCached = failureVia(message, route)) : viaCached);
  let subscriptionChecked: boolean | undefined;
  // A signed-out Claude CLI says "Invalid API key · Please run /login": its way out is the login.
  if (lower.includes("api") && INVALID_KEY.test(lower)) {
    subscriptionChecked = SUBSCRIPTION.test(lower);
    if (!subscriptionChecked || getVia()) return "invalid-key";
  }
  if (lower.includes("credential") && MISSING_CREDENTIAL.test(lower)) return "auth";
  // Before a proxy: a refresh naming its token endpoint is still the agent's own login.
  if (lower.includes("invalid_") && OAUTH_REFRESH.test(lower)) return "subscription-login";
  const isAuth = AUTH.test(lower);
  if (isAuth && getVia()) return "proxy-auth";
  if (subscriptionChecked === undefined ? SUBSCRIPTION.test(lower) : subscriptionChecked) return "subscription-login";
  if ((lower.includes("expired") || lower.includes("revoked")) && EXPIRED_CREDENTIAL.test(lower)) return "auth";
  if (isAuth) return "auth";
  // Last: a cause named in an agent's stderr beats "it quit", which beats a start failure's words (maybe a tool's).
  if (AGENT_EXITED.test(lower)) return "agent-exited";
  if (SPAWN_FAILED.test(lower)) return "spawn-failed";
  return "other";
}

/// `code`: acpmux's typed reason (the turn's `errorCode`), when given.
export function failureKind(message: string | undefined, route?: FailureRoute, code?: string): FailureKind {
  return failureKindCore(message, route, code, false);
}

/// The expired cloud credentials `message` names, with the refresh command when it says which; undefined if none.
function cloudSignIn(message: string, route?: FailureRoute): { command?: string; sso?: boolean } | undefined {
  if (ADC_AUTH_EXPIRED.test(message) || (ADC_REFRESH.test(message) && ADC_WORDS.test(message)))
    // l10n-allow: a shell command, never translated.
    return { command: "gcloud auth application-default login" };
  if (!AWS_AUTH_EXPIRED.test(message)) return undefined;
  if (!AWS_SSO.test(message)) return {};
  // A bare `aws sso login` refreshes the default profile, maybe not the agent's.
  const profile = route?.awsProfile ?? AWS_PROFILE_NAMED.exec(message)?.[1];
  if (!profile || !AWS_PROFILE_NAME.test(profile)) return { sso: true };
  // l10n-allow: a shell command, never translated.
  return { command: `aws sso login --profile ${profile}` };
}

/// Whether the failure is the agent's account itself (out of usage until a reset, or off): its card
/// offers another agent and Sign in with another account (cmux#55066).
export function isAccountLimit(kind: FailureKind): boolean {
  return kind === "usage-limit" || kind === "account-disabled";
}

/// The way out a failure's card offers first: retry, switch model (then Retry), compact an overgrown
/// context, or sign in again (then Retry). Signing in is the footer's (TurnRows.tsx); a trust answer is its card's.
export function failureRecovery(kind: FailureKind): "retry" | "switch-model" | "compact" | "sign-in" | undefined {
  switch (kind) {
    case "context-full":
      return "compact";
    case "subscription-login":
    case "auth":
      return "sign-in";
    // Capacity passes: Continue (or Retry) leads, Switch model beside it (Lawrence 2026-10-29: "should
    // have a try again/continue type button here").
    // Retry fails the same way until the account has credit: another model's route is the way on.
    case "invalid-key":
    case "proxy-auth":
    case "no-credit":
    case "model-not-found":
    case "no-supergrok-access":
    // Out of usage or turned off fails the same on Retry: another agent or account goes on (cmux#55066).
    case "usage-limit":
    case "account-disabled":
    // At the team's cap every cmux-routed call is refused until an admin raises it: use a model on the person's own account.
    case "team-cap":
      return "switch-model";
    case "trust-pending":
    case "trust-untrusted":
    case "no-team-account":
    // Every agent on this acpmux fails the same way until cmux reopens: no button helps.
    case "login-ended":
      return undefined;
    default:
      return "retry";
  }
}

/// The footer's sentence for a failed turn: the cause in plain words, with route and status when known.
/// The raw message stays as detail, never the sentence ("we need to have
/// prettier errors", Leo 2026-10-22).
export function failureCopy(t: Translate, message: string | undefined, route?: FailureRoute, code?: string): string {
  if (cloudClaudeTokenRejected(message, route, code)) return t("turn.failure.claudeCloudSetup");
  const kind = failureKindCore(message, route, code, true);
  if (!message && kind === "other") return t("turn.failed");
  const harness = route?.name || route?.harness || t("turn.failure.theAgent");
  if (isTeamMachineSignIn(kind, route)) return t("turn.failure.cloudTeamMachineNoLogin", { harness });
  if (route?.hostKind === "cloud" && (kind === "auth" || kind === "subscription-login")) {
    const msg = message ?? "";
    let cause: string;
    if (LOST_CREDENTIAL.test(msg)) cause = t("turn.failure.cloudAuthLost", { harness });
    else if (MISSING_CREDENTIAL.test(msg) || NO_CREDENTIAL.test(msg))
      cause = t("turn.failure.cloudAuthMissing", { harness });
    else if (EXPIRED_CREDENTIAL.test(msg)) cause = t("turn.failure.cloudAuthExpired", { harness });
    else {
      const status = message ? STATUS.exec(message)?.[1] : undefined;
      cause = t("turn.failure.cloudAuthRejected", { harness, status: status ? ` (HTTP ${status})` : "" });
    }
    // An older machine signs in via Sign in again's terminal there, not the card: say so.
    return route.terminalSignIn ? `${cause} ${t("turn.failure.cloudSignInInTerminal", { harness })}` : cause;
  }
  switch (kind) {
    case "trust-pending":
      return t("trust.answerFirst");
    case "trust-untrusted":
      return t("trust.notTrustedNoPrompts");
    case "no-team-account":
      return t("turn.failure.noTeamAccount", { harness, command: (message && ADD_COMMAND.exec(message)?.[0]) ?? "" });
    case "needs-credits":
      return t("turn.failure.needsCredits", { harness });
    case "team-cap":
      return t("turn.failure.teamCap", { harness });
    case "needs-mac":
      return t("turn.failure.needsMac", { harness });
    case "login-ended":
      return t("turn.failure.loginEnded", { harness });
    case "no-credit":
      return t("turn.failure.noCredit", { harness });
    case "model-not-found":
      return MODEL_ACCESS.test(message ?? "") ? t("turn.failure.modelAccess") : t("turn.failure.modelNotFound");
    case "no-supergrok-access":
      return t("turn.failure.noSuperGrokAccess");
    case "cloud-auth-expired": {
      const found = message ? cloudSignIn(message, route) : undefined;
      if (found?.command) return t("turn.failure.cloudSignInExpired", { harness, command: found.command });
      return found?.sso
        ? t("turn.failure.cloudSsoExpired", { harness })
        : t("turn.failure.cloudCredentialsExpired", { harness });
    }
    case "usage-limit": {
      // The reset as a time when given, else in the refusal's own words ("Nov 27, 7am (UTC)").
      const resets = limitResetsAt(message);
      const time = resets !== undefined ? resetTime(resets, currentLanguage()) : limitResetWords(message);
      return time ? t("turn.failure.usageLimitUntil", { harness, time }) : t("turn.failure.usageLimit", { harness });
    }
    case "account-disabled":
      return t("turn.failure.accountDisabled", { harness });
    case "rate-limited": {
      // A used-up limit naming its reset says when, not "in a moment" (it can be days).
      const resets = limitResetsAt(message);
      return resets === undefined
        ? t("turn.failure.rateLimited", { harness })
        : t("turn.failure.usageLimitResets", { harness, time: resetTime(resets, currentLanguage()) });
    }
    case "gateway-stalled": {
      const time = message ? GATEWAY_STALLED.exec(message)?.[1] : undefined;
      return t("turn.failure.gatewayStalled", { harness, time: time ?? "60s" });
    }
    case "unreachable": {
      const via = failureVia(message, route);
      return via ? t("turn.failure.unreachableVia", { harness, via }) : t("turn.failure.unreachable", { harness });
    }
    case "invalid-key":
      return t("turn.failure.invalidKey", { harness });
    case "proxy-auth": {
      const via = failureVia(message, route);
      const status = message ? STATUS.exec(message)?.[1] : undefined;
      return t("turn.failure.proxyAuth", { harness, via: via ?? "", status: status ?? "401" });
    }
    case "subscription-login":
      return t("turn.failure.signedOut", { harness });
    case "auth": {
      const status = message ? STATUS.exec(message)?.[1] : undefined;
      return t("turn.failure.auth", { harness, status: status ?? "401" });
    }
    case "disk-full":
      return t("turn.failure.diskFull", { harness });
    case "context-full":
      return t("turn.failure.contextFull", { harness });
    case "codex-config": {
      const path = message ? CODEX_CONFIG_AT.exec(message)?.[1] : undefined;
      return path ? t("turn.failure.codexConfigAt", { harness, path }) : t("turn.failure.codexConfig", { harness });
    }
    case "tailscale":
      return t("turn.failure.tailscale", { harness });
    case "agent-exited":
      return t("turn.failure.agentExited", { harness });
    case "spawn-failed":
      return t("turn.failure.spawnFailed", { harness });
    default:
      return t("turn.failure.generic", { harness });
  }
}

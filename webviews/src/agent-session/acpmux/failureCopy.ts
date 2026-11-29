import {
  isAccountLimit as isUpstreamAccountLimit,
  isCapacity as isUpstreamCapacity,
} from "../../../../web/services/upstreamError";
import { agentKey } from "../shared/agentKey";
import { currentLanguage, type Translate } from "./i18n";
import { resetTime } from "./usageLimits";

/// Why a turn failed, as the user can act on it (ROUTES R0, cx-w10a). Errors from harnesses are user-facing
/// text, but a 401 from a proxy, a bad API key, a rate limit that mentions authentication and the CLI's own
/// expired login are different problems with different ways out; only `subscription-login` asks to sign in.
export type FailureKind =
  | "trust-pending"
  | "trust-untrusted"
  | "no-team-account"
  | "needs-credits"
  | "team-cap"
  | "needs-mac"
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

/// Who served the turn, for the copy: the harness profile's display name and id (`claude`, `claude-sr`, ...).
export type FailureRoute = {
  name?: string;
  harness?: string;
  hostKind?: "local" | "cloud";
  host?: string;
  /// A Cloud team machine whose start passed no personal Claude login (the host's handshake
  /// `cloudTeamMachine`: CloudHarnessLoginDecision skipped it as `guest-not-owner`, guest `team`).
  teamMachine?: boolean;
  /// The AWS profile the chat's agent signs in with (its `AWS_PROFILE`), when the host knows it: an
  /// expired SSO sign-in names it in `aws sso login --profile`.
  awsProfile?: string;
  /// A Cloud chat whose machine's acpmux runs no in-card sign-in (an older machine, no
  /// `agent-login-v1`): the card's Sign in again runs the agent's own login in a terminal on that
  /// machine instead (``terminalSignIn`` in cloudAgentLogin.ts), and its sentence says why.
  terminalSignIn?: boolean;
};

/// CodeRouter's refusal on a team Cloud machine whose team has no account for the agent: a 403
/// `no_account_configured` (web/services/coderouter/noAccountMessage.ts). Codex shows only the body's
/// `error.message`, so its fixed opening is the signal; the second form is the server's text before
/// it said so. A team machine refuses own sign-ins, so neither waiting nor signing in helps: the
/// way out is an account added for the team, with the `cr add <agent>` the refusal names.
const NO_TEAM_ACCOUNT = /needs a team account on this machine|account is shared with this Cloud machine's team/i;
const ADD_COMMAND = /\bcr add (?:codex|claude|opencode)\b/;
/// The cmux model router refused the call for want of credits or a plan (backend inference/route.ts:
/// 402 `inference.plan_required` or `credits.insufficient`). Its Messages endpoint passes on only the
/// message text, so the router's own two sentences (backend inference/route.ts) or its codes are the
/// signal; any other text that merely mentions cmux credits is not.
const NEEDS_CREDITS =
  /AI models need cmux credits, your own API key, or a paid plan|Not enough cmux credits for this call|\binference\.plan_required\b|\bcredits\.insufficient\b/i;
/// The cmux model router refused the call because the team reached its spending cap for the billing
/// period (backend inference/route.ts: 402 `team.cap_reached`, typed `insufficient_quota`; cmux#39915).
/// Neither waiting nor the person's own credit helps: an admin raises the cap, or a model on the
/// person's own account goes on. Before every quota and credit rule, which its type would match.
/// A Cloud chat on the owner's credential, which only their Mac sends, on a machine that resumed and
/// has not got it back yet: acpmux refuses the start with these words (`hub/credentials.rs`
/// `NEEDS_MAC_TEXT`, errorKind `credentials.needs_mac`) rather than letting the harness say "Not logged in".
const NEEDS_MAC = /needs the Mac to sign in: open cmux/i;
const TEAM_CAP = /\bteam\.cap_reached\b|team reached its (?:spending|monthly usage) cap/i;
/// The account behind the chat's own API key has no credit left: Anthropic's "credit balance is too
/// low", OpenAI's `insufficient_quota` ("You exceeded your current quota") and
/// `billing_hard_limit_reached`, a gateway's "insufficient credits". Not a rate limit: waiting does not
/// help, and OpenAI sends it as a 429, so it goes before the rate check (saysRateLimited).
const NO_CREDIT =
  /credit balance (?:is )?too low|billing[ _-]hard[ _-]limit|exceeded your current quota|\binsufficient credits?\b|insufficient balance|no resource package|\b1113\b|payment required/i;
const MODEL_ACCESS =
  /(?:no|does not have|do not have) access to (?:the )?model|model.*does not exist or you do not have access/i;
/// `insufficient_quota` alone is weaker: the cmux model router types its own rate limits with it (a
/// 429 `free.rate`, "too many requests; wait a moment", backend inference/free.ts; a team's
/// `inference.daily_limit`). It counts only without a router code or rate words beside it.
const INSUFFICIENT_QUOTA = /insufficient[ _-]quota/i;
const ROUTER_LIMIT = /too many requests|rate.?limit|wait a moment/i;
/// The cmux model router's own refusal codes (backend inference/): `free.rate`, `free.quota` (429s
/// typed `insufficient_quota`), `inference.daily_limit`, `budget.exhausted` (a 429),
/// `usage.included_reached` (a 402) and the rest of its `free.*`, `inference.*`, `budget.*` and
/// `usage.*` codes. Never the account behind the chat's own key, whatever status or type comes with
/// them: none of them is `no-credit`. Matched by the code's form, so a new backend code needs no
/// edit here (failureCopy.test.ts reads them from the backend), and only as a whole dotted token:
/// never part of a URL or hostname (`inference.baseten.co`).
const ROUTER_CODE = /(?<![\w./:-])(?:free|inference|budget|usage)\.[a-z_]+(?![\w./-])/i;
/// The cloud provider credentials a Bedrock or Vertex chat uses have expired or were refused: the AWS
/// SDK's `ExpiredToken`, `ExpiredTokenException`, `UnrecognizedClientException`, "The security token
/// included in the request is expired", "Could not load credentials", an expired SSO session; Google's
/// "Reauthentication is needed", "Could not load the default credentials", or `invalid_grant` /
/// `invalid_rapt` where application default credentials or Vertex are named. Its way out is the
/// provider's own login, not the agent's.
const AWS_AUTH_EXPIRED =
  /\bExpiredToken(?:Exception)?\b|\bUnrecognizedClientException\b|security token included in the request is (?:expired|invalid)|could not load credentials|\bSSO session\b.{0,60}\bexpired\b|token has expired and refresh failed/i;
/// `aws sso login` fixes only an SSO sign-in; static keys fail with the same exceptions.
const AWS_SSO = /\bSSO\b|token has expired and refresh failed/i;
/// The profile an error names (`--profile work`, `profile: work`, `profile "work"`), never the words
/// after "this profile". The whole value is taken, up to a space, quote or separator, and checked as one:
/// `profile: "work/admin"` is no profile name, never `work`. A profile name that is not one never
/// reaches a command.
const AWS_PROFILE_NAMED = /(?:--profile\s+|\bprofile\s*[:=]\s*["']?|\bprofile\s+["'])([^\s"'`,;()]+)/i;
const AWS_PROFILE_NAME = /^[A-Za-z0-9_.-]{1,64}$/;
const ADC_AUTH_EXPIRED = /reauthentication is needed|could not load the default credentials/i;
/// `invalid_grant` alone is the agent's own OAuth refresh (SUBSCRIPTION), Gemini's through
/// google-auth-library included: application default credentials or Vertex must be named.
const ADC_REFRESH = /\binvalid_(?:grant|rapt)\b/i;
const ADC_WORDS = /application[ _-]default|aiplatform\.googleapis|\bvertex\b|CLAUDE_CODE_USE_VERTEX|gcloud auth/i;
/// The conversation outgrew the model's context window: Claude's "Prompt is too long", OpenAI's
/// `context_length_exceeded` and "maximum context length", Codex's "exceeds the context window".
/// Sending the same prompt into the same history fails the same way, so its way out is Compact
/// (Leo's sustained chats hit it by definition). Not "too many tokens", which is a per-minute limit.
const CONTEXT_FULL =
  /prompt is too long|input is too long|context[ _-]?length[ _-]?exceeded|maximum context length|exceeds? (?:the )?(?:model's )?(?:maximum )?context(?: window| length| limit)?|context (?:window|limit) (?:is )?(?:full|exceeded)/i;
/// Capacity (503, 529, overloaded, at capacity, "no non-exhausted", "at its call limit") and an
/// account's rate limit (429, rate limit, too many requests) are read by the vocabulary every surface
/// shares (web/services/upstreamError.ts, the port of the cmux-upstream-error crate), so the card
/// reads a string the way acpmux, OptChat and CodeRouter do. RATE_WORDS is this card's own wider net.
const RATE_WORDS = /rate.?limit|usage limit|quota|service unavailable/i;
function saysRateLimited(message: string): boolean {
  return isUpstreamCapacity(message) || isUpstreamAccountLimit(message) || RATE_WORDS.test(message);
}

/// The sr2 gateway answered its own first-byte deadline before it ever called the model (subrouter
/// `first_byte_deadline.go`: "subrouter gateway had no response within 1m0s (before the upstream
/// call); retry"). It is a 503 `overloaded_error`, so it read as a rate limit, and the card said
/// "rate limited or out of capacity" while the model and the account were fine and the gateway
/// itself was stuck (cmux#57823: GUI chats "rate limited" while terminal sr2 worked; the gateway's
/// failover moves were queued behind one lock). The time it waited is the capture.
const GATEWAY_STALLED = /gateway had no response within (\d[\dhms.]*)\s*\(before the upstream call\)/i;
const UNREACHABLE =
  /ECONNREFUSED|ENOTFOUND|ETIMEDOUT|EAI_AGAIN|ECONNRESET|EHOSTUNREACH|fetch failed|socket hang up|connection (?:refused|reset|closed|error)|could not (?:connect|resolve)|network (?:error|is unreachable)|\bunreachable\b|timed out/i;
/// The connection-drop words acpmux retries by itself (`hub/turn_errors.rs` `says_connection_dropped`)
/// that UNREACHABLE lacks. Codex's commonest network failure is "stream disconnected before completion:
/// error sending request for url (…)" (cmuxterm-hq#4879, finding 10). Like acpmux (`is_transport_error`),
/// they count only when no sign-in or key is named beside them. Not "broken pipe": an agent that quit.
const DROPPED =
  /stream disconnected|error sending request|connection (?:aborted|lost)|upstream connect error|premature close|other side closed|gateway timeout/i;
/// A key the provider no longer accepts, including one it expired (OpenCode Go: "This API key has
/// expired … Signing in again will not renew this key", `api_key_expired`): a new key fixes it, a
/// sign-in does not.
const INVALID_KEY =
  /invalid[ _-]?(?:x-)?api[ _-]?key|incorrect api key|api key (?:is )?(?:missing|not set|not found|invalid)|no api key|(?:ANTHROPIC|OPENAI)_API_KEY|api[ _-]?key (?:has |is )?(?:expired|revoked)|expired api[ _-]?key|api_key_expired/i;
const SUBSCRIPTION =
  /not logged in|login required|please (?:run )?\/login|(?:claude|codex) (?:auth )?login|oauth token (?:has )?expired|session (?:has )?expired|refresh token|invalid_grant|invalid_rapt|sign(?:ed)? ?in again/i;
const AUTH = /\b40[13]\b|unauthori[sz]ed|forbidden|authenticat|\boauth\b/i;
/// The agent's own OAuth refresh was refused (`invalid_grant`, `invalid_rapt`): its way out is its own
/// sign-in, whatever host the message names (the token endpoint is no proxy).
const OAUTH_REFRESH = /\binvalid_(?:grant|rapt)\b/i;
const MISSING_CREDENTIAL =
  /(?:provider )?credentials? (?:is |are )?(?:missing|not configured|not set)|no provider credentials?/i;
/// A Cloud machine's agent with no credential at all, not a refused one (cmux#57418): Claude Code's
/// "Not logged in · Please run /login" and acpmux's "has no model route" / "is not signed in here".
/// The Cloud card says it is missing, where "rejected" misstated it; the kind stays as it was.
const NO_CREDENTIAL = /not logged in|has no model route|not signed in here/i;
/// acpmux's words for a Cloud chat whose sign-in from the Mac the machine lost when its acpmux
/// restarted (`claude_auth::lost_credential_text`, cmux#57418): the real cause, not "missing".
const LOST_CREDENTIAL = /lost the \S+ sign-in your Mac sent/i;
const EXPIRED_CREDENTIAL =
  /(?:credential|token|session).{0,24}(?:expired|revoked)|(?:expired|revoked).{0,24}(?:credential|token|session)/i;
/// A full disk, here or on the chat's machine: before every other kind, since what it broke (a
/// write, a socket, the agent) reads as that kind too.
const DISK_FULL = /ENOSPC|no space left on device|disk (?:is )?full|out of disk space|disk quota exceeded|EDQUOT/i;
/// A chat on another machine that its tailnet no longer reaches: the tailnet named, and a sign that
/// it did not connect. A tailnet host that answered (a 401, a 529) is that answer, not Tailscale,
/// even when its body says "logged out" (`ANSWERED`).
const TAILSCALE = /tailscale|tailnet|\.ts\.net\b/i;
/// URLs and tailnet host names, with their paths and ports: their words are not a host's answer. They
/// end at a quote, bracket or comma, so a serialized error's next field (`"status":401`) stays.
const ADDRESSES = /https?:\/\/[^\s"'<>()[\]{},]+|[^\s"'<>()[\]{},:/]+\.ts\.net[^\s"'<>()[\]{},]*/gi;
/// An HTTP refusal: a status or its reason phrase. Not "oauth" or "authentication", which name what
/// was being attempted ("OAuth token refresh failed: … i/o timeout") rather than a reply.
const ANSWERED = /\b40[13]\b|unauthori[sz]ed|forbidden/i;
/// The connection itself failed, so no host answered whatever the rest of the message says.
const DIAL_FAILED = /dial tcp|i\/o timeout|no route to host|connection refused|ECONNREFUSED|EHOSTUNREACH|ETIMEDOUT/i;
const TAILNET_DOWN = /not connected|logged out|needs login|is (?:down|stopped|offline)|no route/i;
/// The agent's process ended mid-turn (acpmux's "agent process closed", a signal, a broken pipe).
const AGENT_EXITED =
  /agent process (?:closed|exited|died|ended)|(?:agent|process) exited (?:unexpectedly|with)|exited with (?:code|status|signal)|terminated by signal|\bSIG(?:KILL|TERM|SEGV|ABRT|BUS)\b|broken pipe|\bEPIPE\b/i;
/// The agent never started (its command missing, a spawn refused). The same words can be a tool's
/// in the agent's stderr ("pnpm: command not found"), so they count only when nothing says the
/// agent ran and quit; acpmux's typed `spawn.failed` names a start that failed either way.
const SPAWN_FAILED =
  /failed to (?:spawn|start|launch)|could not (?:spawn|start|launch)|\bspawn\b.*\bENOENT\b|command not found/i;
/// acpmux's typed reasons (`errorCode`), by the words in them: the kind its text would give, when
/// the text says less.
const TYPED: readonly [RegExp, FailureKind][] = [
  [/^model_not_found$/, "model-not-found"],
  [/^subscription\.no_supergrok_access$/, "no-supergrok-access"],
  // acpmux's account kinds (recovery.rs `usage.limit`, `account.disabled`; cmux#55066).
  [/^usage\.limit$/i, "usage-limit"],
  [/^account\.disabled$/i, "account-disabled"],
  // The cmux model router's own codes, when they reach the turn typed.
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
const CODEX_CONFIG = /failed to (?:re)?load workspace requirements/i;
/// The path may hold spaces; it ends at the first `:LINE:COLUMN` that ends a word.
const CODEX_CONFIG_AT = /invalid configuration at (.+?):\d+:\d+(?!\S)/i;
/// The agent's account used up a usage limit that resets later (cmux#55066): Claude Code's "You've hit
/// your weekly limit · resets Nov 27, 7am (UTC)" and "Claude AI usage limit reached|1764000000", Codex's
/// "You've hit your usage limit. … try again at 6:43 PM." Retrying fails the same way until the reset:
/// another agent or another account goes on now. acpmux types the same words `usage.limit`
/// (usage_limit.rs); this reads an older machine's untyped text. Never the cmux model router's own codes.
const USAGE_LIMIT =
  /hit your (?:(?:[\w-]+ ){0,2}(?:usage|weekly|session|daily|monthly|5-hour|five-hour|opus|sonnet|fable) )?limit\b|(?:usage|weekly|session) limit reached|reached your (?:weekly|session|usage) limit|out of extra usage/i;
/// The agent's provider turned the account off: "This organization has been disabled.", a suspended or
/// banned account. No wait helps: another agent or another account does.
const ACCOUNT_DISABLED = /\b(?:organization|account) (?:has been|is|was) (?:disabled|suspended|banned|deactivated)\b/i;
/// The reset a used-up limit states in words: after "resets" (Claude Code) or "try again at/in"
/// (Codex), to the end of its sentence, without a bracket it did not open.
const RESET_WORDS = /\b(?:resets|reset at|try again (?:at|in|after))\s+([^\n|"`]+)/i;

/// The reset `message` states in words ("Nov 27, 7am (UTC)", "6:43 PM", "in 3h"), or undefined.
export function limitResetWords(message: string | undefined): string | undefined {
  const found = message ? RESET_WORDS.exec(message)?.[1] : undefined;
  if (!found) return undefined;
  let depth = 0;
  let end = found.length;
  for (let i = 0; i < found.length; i++) {
    const c = found[i];
    if (c === "(") depth++;
    else if (c === ")") {
      if (depth === 0) {
        end = i;
        break;
      }
      depth--;
    } else if (c === "." && depth === 0 && found[i + 1] === " ") {
      end = i;
      break;
    }
  }
  const words = found
    .slice(0, end)
    .trim()
    .replace(/[.,;]+$/, "")
    .trim();
  return words && words.length <= 80 ? words : undefined;
}

/// When a used-up limit resets, where the refusal says so as a time: Claude Code's subscription limit
/// ("Claude AI usage limit reached|1764000000", epoch seconds) and a JSON `resets_at` / `resetsAt`
/// (ISO or epoch seconds). A wait that only says "in 3h" names no time to show.
const RESET_EPOCH = /limit reached\|(\d{10})\b/i;
const RESET_FIELD = /"resets?_?[aA]t"\s*:\s*(?:"([^"]+)"|(\d{10}))/;

/// The reset time (epoch seconds) a rate-limited `message` names, or undefined.
export function limitResetsAt(message: string | undefined): number | undefined {
  if (!message) return undefined;
  const epoch = RESET_EPOCH.exec(message)?.[1];
  const field = RESET_FIELD.exec(message);
  const seconds = epoch
    ? Number(epoch)
    : field?.[2]
      ? Number(field[2])
      : field?.[1]
        ? Date.parse(field[1]) / 1000
        : Number.NaN;
  return Number.isFinite(seconds) && seconds > 0 ? Math.floor(seconds) : undefined;
}

const URL_HOST = /https?:\/\/([^\s/'")\]]+)/i;
const STATUS = /\b([45]\d\d)\b/;
/// Harness profiles that reach their provider through a proxy acpmux knows by name.
const PROXY_PROFILES: Record<string, string> = { "claude-sr": "subrouter", "claude-cr": "CodeRouter" };
const PROVIDER_HOSTS = /(?:^|\.)(?:anthropic\.com|openai\.com|chatgpt\.com|claude\.ai)(?::\d+)?$/i;

/// True for any failure the old copy treated as "sign-in expired" (kept for callers that only need the flag).
export function isAuthenticationFailure(message: string | undefined): boolean {
  const kind = failureKind(message);
  return kind === "subscription-login" || kind === "auth";
}

export function cloudClaudeTokenRejected(message?: string, route?: FailureRoute, code?: string): boolean {
  if (
    route?.hostKind !== "cloud" ||
    route.teamMachine ||
    agentKey(route.harness?.split("/").pop() ?? "") !== "claude"
  ) {
    return false;
  }
  if (code === "claude_cloud_token_rejected") return true;
  const detail = message ?? "";
  // Older Cloud daemons keep the provider's OAuth rejection in their explanation.
  return (
    !UNREACHABLE.test(detail) &&
    !saysRateLimited(detail) &&
    /\bsetup[- ]token\b/i.test(detail) &&
    /\boauth token (?:has been |has |is )?(?:expired|revoked|invalid)\b/i.test(detail)
  );
}

/// A Claude sign-in failure on a team Cloud machine (`route.teamMachine`): cmux passes no personal
/// login to a machine teammates share, so neither the person's own sign-in nor a login transfer gets
/// it signed in (the transfer refuses: "Personal credentials can only be transferred to a Cloud
/// machine you own"). Its card says so and offers Switch model and Use an API key instead.
export function isTeamMachineSignIn(kind: FailureKind, route?: FailureRoute): boolean {
  return (
    route?.hostKind === "cloud" &&
    route.teamMachine === true &&
    (kind === "auth" || kind === "subscription-login") &&
    agentKey(route.harness?.split("/").pop() ?? "claude") === "claude"
  );
}

/// The proxy or endpoint a failure names: a host in the message that is not the provider's, else the
/// profile's known proxy. Undefined for a direct route.
export function failureVia(message: string | undefined, route?: FailureRoute): string | undefined {
  const host = message ? URL_HOST.exec(message)?.[1] : undefined;
  if (host && !PROVIDER_HOSTS.test(host)) return host;
  return route?.harness ? PROXY_PROFILES[route.harness] : undefined;
}

/// `code`: acpmux's typed reason for the failure (the turn's `errorCode`), when it gives one.
export function failureKind(message: string | undefined, route?: FailureRoute, code?: string): FailureKind {
  if (TEAM_CAP.test(message ?? "") || TEAM_CAP.test(code ?? "")) return "team-cap";
  // Before every sign-in kind: no sign-in on the machine helps, the owner's Mac sends it.
  if (NEEDS_MAC.test(message ?? "")) return "needs-mac";
  if (cloudClaudeTokenRejected(message, route, code)) return "auth";
  const typed = code ? TYPED.find(([words]) => words.test(code))?.[1] : undefined;
  // The router types its own limits `insufficient_quota` too: its code in the text makes it a limit.
  if (typed === "no-credit" && message && ROUTER_CODE.test(message)) return "rate-limited";
  if (typed) return typed;
  if (!message) return "other";
  if (/\btrust\.pending\b/i.test(message)) return "trust-pending";
  if (/\btrust\.untrusted\b/i.test(message)) return "trust-untrusted";
  // Before capacity and sign-in: neither waiting, another model nor a sign-in fixes it.
  if (NO_TEAM_ACCOUNT.test(message) && ADD_COMMAND.test(message)) return "no-team-account";
  // Before capacity and keys: the router's words name an API key and its 402 reads as quota.
  if (NEEDS_CREDITS.test(message)) return "needs-credits";
  if (DISK_FULL.test(message)) return "disk-full";
  // Before capacity: a refused request's body can name the quota it was measured against.
  if (CONTEXT_FULL.test(message)) return "context-full";
  // Before capacity: OpenAI's out-of-credit answer is a 429 that names a quota.
  if (
    !ROUTER_CODE.test(message) &&
    (NO_CREDIT.test(message) || (INSUFFICIENT_QUOTA.test(message) && !ROUTER_LIMIT.test(message)))
  )
    return "no-credit";
  // Before capacity: an account out of usage until a reset, or turned off, is not a moment's limit.
  if (!ROUTER_CODE.test(message) && ACCOUNT_DISABLED.test(message)) return "account-disabled";
  if (!ROUTER_CODE.test(message) && USAGE_LIMIT.test(message)) return "usage-limit";
  if (cloudSignIn(message)) return "cloud-auth-expired";
  // Before capacity: the gateway's own deadline is a 503 `overloaded_error`, but no model refused it.
  if (GATEWAY_STALLED.test(message)) return "gateway-stalled";
  // Capacity and network first: their messages often mention authentication or keys in passing.
  if (/model[_ ]not[_ ]found/i.test(message) || MODEL_ACCESS.test(message)) return "model-not-found";
  if (saysRateLimited(message)) return "rate-limited";
  // Connection words count only outside addresses: a URL's path or query (`…/oauth/token`,
  // `?error=ETIMEDOUT`) names what was asked, not what happened.
  const words = message.replace(ADDRESSES, " ");
  // An HTTP refusal came from a host that answered: the tailnet reached it. A failed dial outranks it.
  const dialFailed = DIAL_FAILED.test(words);
  const answered = !dialFailed && ANSWERED.test(words);
  if (TAILSCALE.test(message) && !answered && (dialFailed || UNREACHABLE.test(words) || TAILNET_DOWN.test(words)))
    return "tailscale";
  if (UNREACHABLE.test(words)) return "unreachable";
  const signIn = [INVALID_KEY, SUBSCRIPTION, AUTH, MISSING_CREDENTIAL, EXPIRED_CREDENTIAL].some((re) => re.test(words));
  if (DROPPED.test(words) && !signIn) return "unreachable";
  // After the network: a cloud config bundle that timed out is a connection, not the file.
  if (CODEX_CONFIG.test(message) && !signIn) return "codex-config";
  const via = failureVia(message, route);
  // A signed-out Claude CLI says "Invalid API key · Please run /login": its way out is the login.
  if (INVALID_KEY.test(message) && !(SUBSCRIPTION.test(message) && !via)) return "invalid-key";
  if (MISSING_CREDENTIAL.test(message)) return "auth";
  // Before a proxy: a refresh that names its token endpoint is still the agent's own login.
  if (OAUTH_REFRESH.test(message)) return "subscription-login";
  if (AUTH.test(message) && via) return "proxy-auth";
  if (SUBSCRIPTION.test(message)) return "subscription-login";
  if (EXPIRED_CREDENTIAL.test(message)) return "auth";
  if (AUTH.test(message)) return "auth";
  // Last: the cause an agent's stderr names (above) says more than that it quit, and that it quit
  // says more than a start failure's words, which may be a tool's.
  if (AGENT_EXITED.test(message)) return "agent-exited";
  if (SPAWN_FAILED.test(message)) return "spawn-failed";
  return "other";
}

/// The expired cloud provider credentials `message` names, with the command that refreshes them when
/// the message says which one does; undefined when it names none.
function cloudSignIn(message: string, route?: FailureRoute): { command?: string; sso?: boolean } | undefined {
  if (ADC_AUTH_EXPIRED.test(message) || (ADC_REFRESH.test(message) && ADC_WORDS.test(message)))
    // l10n-allow: a shell command the person runs, never translated.
    return { command: "gcloud auth application-default login" };
  if (!AWS_AUTH_EXPIRED.test(message)) return undefined;
  if (!AWS_SSO.test(message)) return {};
  // A bare `aws sso login` refreshes the default profile, which may not be the one the agent uses.
  const profile = route?.awsProfile ?? AWS_PROFILE_NAMED.exec(message)?.[1];
  if (!profile || !AWS_PROFILE_NAME.test(profile)) return { sso: true };
  // l10n-allow: a shell command the person runs, never translated.
  return { command: `aws sso login --profile ${profile}` };
}

/// Whether a failure is the agent's account itself (out of usage until a reset, or turned off): its card
/// offers another agent and Sign in with another account (cmux#55066).
export function isAccountLimit(kind: FailureKind): boolean {
  return kind === "usage-limit" || kind === "account-disabled";
}

/// The way out a failure's card offers first: send the prompt again, move to another model (with
/// Retry after it), compact a chat that outgrew its context window, or sign the agent in again
/// (each with Retry after it, for once that is done). Signing in is the footer's (TurnRows.tsx); a trust answer is its card's.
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
    // An account out of usage or turned off fails the same way on Retry: another agent or another
    // account goes on (cmux#55066).
    case "usage-limit":
    case "account-disabled":
    // At the team's cap every cmux-routed call is refused until an admin raises it: a model on the
    // person's own account is the way on.
    case "team-cap":
      return "switch-model";
    case "trust-pending":
    case "trust-untrusted":
    case "no-team-account":
      return undefined;
    default:
      return "retry";
  }
}

/// The footer's sentence for a failed turn: the cause in plain words with the route and status when known.
/// The agent's raw message stays available as the detail, never as the sentence ("we need to have
/// prettier errors", Leo 2026-10-22): an unknown failure still reads human.
export function failureCopy(t: Translate, message: string | undefined, route?: FailureRoute, code?: string): string {
  if (cloudClaudeTokenRejected(message, route, code)) return t("turn.failure.claudeCloudSetup");
  const kind = failureKind(message, route, code);
  if (!message && kind === "other") return t("turn.failed");
  const harness = route?.name || route?.harness || t("turn.failure.theAgent");
  const via = failureVia(message, route);
  const status = message ? STATUS.exec(message)?.[1] : undefined;
  if (isTeamMachineSignIn(kind, route)) return t("turn.failure.cloudTeamMachineNoLogin", { harness });
  if (route?.hostKind === "cloud" && (kind === "auth" || kind === "subscription-login")) {
    const cause = LOST_CREDENTIAL.test(message ?? "")
      ? t("turn.failure.cloudAuthLost", { harness })
      : [MISSING_CREDENTIAL, NO_CREDENTIAL].some((re) => re.test(message ?? ""))
        ? t("turn.failure.cloudAuthMissing", { harness })
        : EXPIRED_CREDENTIAL.test(message ?? "")
          ? t("turn.failure.cloudAuthExpired", { harness })
          : t("turn.failure.cloudAuthRejected", { harness, status: status ? ` (HTTP ${status})` : "" });
    // An older machine signs in through Sign in again's terminal there, not in the card: say why.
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
      // The reset as a time where the refusal gives one, else in its own words ("Nov 27, 7am (UTC)").
      const resets = limitResetsAt(message);
      const time = resets !== undefined ? resetTime(resets, currentLanguage()) : limitResetWords(message);
      return time ? t("turn.failure.usageLimitUntil", { harness, time }) : t("turn.failure.usageLimit", { harness });
    }
    case "account-disabled":
      return t("turn.failure.accountDisabled", { harness });
    case "rate-limited": {
      // A used-up limit that names its reset says when, not "in a moment" (it can be hours or days).
      const resets = limitResetsAt(message);
      return resets === undefined
        ? t("turn.failure.rateLimited", { harness })
        : t("turn.failure.usageLimitResets", { harness, time: resetTime(resets, currentLanguage()) });
    }
    case "gateway-stalled": {
      const time = message ? GATEWAY_STALLED.exec(message)?.[1] : undefined;
      return t("turn.failure.gatewayStalled", { harness, time: time ?? "60s" });
    }
    case "unreachable":
      return via ? t("turn.failure.unreachableVia", { harness, via }) : t("turn.failure.unreachable", { harness });
    case "invalid-key":
      return t("turn.failure.invalidKey", { harness });
    case "proxy-auth":
      return t("turn.failure.proxyAuth", { harness, via: via ?? "", status: status ?? "401" });
    case "subscription-login":
      return t("turn.failure.signedOut", { harness });
    case "auth":
      return t("turn.failure.auth", { harness, status: status ?? "401" });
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

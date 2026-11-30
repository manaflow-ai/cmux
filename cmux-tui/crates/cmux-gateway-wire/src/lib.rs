//! The fixed names an account gateway (a proxy that spreads Claude and Codex requests over a
//! pool of accounts) reads and writes: request headers, environment variables, state paths,
//! launcher words and the persisted route kind. These are wire and on-disk contracts shared
//! with deployed gateways and with routes users already saved, so their values stay exactly
//! as they are; every other name in the code base says "gateway". Change a value here only
//! together with the gateway that reads it.

/// The gateway's product word, as its own names spell it.
const WORD: &str = "subrouter";

/// The request header carrying a call's priority class (`interactive`, `background`, ...).
pub const PRIORITY_HEADER: &str = "X-Subrouter-Priority";
/// [`PRIORITY_HEADER`] lowercase, as a header-line prefix compares it.
pub const PRIORITY_HEADER_LOWER: &str = "x-subrouter-priority";
/// The env var a launch reads the priority class from.
pub const PRIORITY_ENV: &str = "SUBROUTER_PRIORITY";

/// The request header pinning one conversation to one upstream account.
pub const SESSION_HEADER: &str = "X-Subrouter-Session";
/// The env var naming that conversation's key.
pub const SESSION_KEY_ENV: &str = "SUBROUTER_SESSION_KEY";
/// `1`: send [`SESSION_KEY_ENV`] as [`SESSION_HEADER`].
pub const SESSION_HEADER_ENV: &str = "SUBROUTER_SESSION_HEADER";

/// The header line a Claude client sends a gateway server so it answers as Claude.
pub const AGENT_HEADER_LINE: &str = "X-Subrouter-Agent: claude";
/// The placeholder auth token a gateway server accepts (it holds the real logins).
pub const AUTH_TOKEN: &str = WORD;
/// The env var naming a gateway server's URL.
pub const URL_ENV: &str = "SUBROUTER_URL";
/// Env vars of the gateway's own Claude launcher, passed through untouched.
pub const CLAUDE_ENV_PREFIX: &str = "SUBROUTER_CLAUDE_";
/// The env var overriding the gateway's state folder.
pub const STATE_DIR_ENV: &str = "SUBROUTER_STATE_DIR";
/// The gateway's state folder under the home folder.
pub const STATE_DIR: &str = ".subrouter";
/// Its server list, under the home folder.
pub const SERVERS_JSON: &str = ".subrouter/codex/servers.json";
/// The prefix of the gateway CLI's own error lines.
pub const ERROR_PREFIX: &str = "subrouter:";
/// The gateway CLI's long program name (the short one is `sr`).
pub const PROGRAM: &str = WORD;
/// The gateway server's health path.
pub const HEALTH_PATH: &str = "/_subrouter/health";
/// The persisted route kind of a gateway route, as routes saved before the neutral name read.
pub const LEGACY_ROUTE_KIND: &str = WORD;
/// The Codex `model_provider` id a gateway-routed Codex config names.
pub const CODEX_PROVIDER: &str = WORD;

/// The second-generation gateway's base-URL env var.
pub const V2_BASE_URL_ENV: &str = "SUBROUTER2_BASE_URL";
/// Its placeholder auth token.
pub const V2_AUTH_TOKEN: &str = "subrouter2";
/// Its cost-label opt-out env var.
pub const V2_COST_LABELS_OFF_ENV: &str = "SUBROUTER2_COST_LABELS";

/// Whether `name` (a host name, a route label) names a gateway server.
pub fn names_gateway(name: &str) -> bool {
    name.to_ascii_lowercase().contains(WORD)
}

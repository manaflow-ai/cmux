//! The fixed names an account gateway (a proxy that spreads Claude and Codex requests over a
//! pool of accounts) reads and writes: request headers, environment variables, state paths,
//! launcher words and the persisted route kind. These are wire and on-disk contracts shared
//! with deployed gateways and with routes users already saved, so their values stay exactly
//! as they are; every other name in the code base says "gateway". Change a value here only
//! together with the gateway that reads it.

/// One of the names below as a string literal, for `concat!` (a test building a header line):
/// `concat!(cmux_gateway_wire::wire!(PRIORITY_HEADER), ": background")`.
#[macro_export]
macro_rules! wire {
    (WORD) => {
        "subrouter"
    };
    (PRIORITY_HEADER) => {
        "X-Subrouter-Priority"
    };
    (PRIORITY_HEADER_LOWER) => {
        "x-subrouter-priority"
    };
    (PRIORITY_ENV) => {
        "SUBROUTER_PRIORITY"
    };
    (SESSION_HEADER) => {
        "X-Subrouter-Session"
    };
    (SESSION_KEY_ENV) => {
        "SUBROUTER_SESSION_KEY"
    };
    (SESSION_HEADER_ENV) => {
        "SUBROUTER_SESSION_HEADER"
    };
    (AGENT_HEADER_LINE) => {
        "X-Subrouter-Agent: claude"
    };
    (URL_ENV) => {
        "SUBROUTER_URL"
    };
    (CLAUDE_ENV_PREFIX) => {
        "SUBROUTER_CLAUDE_"
    };
    (STATE_DIR_ENV) => {
        "SUBROUTER_STATE_DIR"
    };
    (STATE_DIR) => {
        ".subrouter"
    };
    (SERVERS_JSON) => {
        ".subrouter/codex/servers.json"
    };
    (ERROR_PREFIX) => {
        "subrouter:"
    };
    (HEALTH_PATH) => {
        "/_subrouter/health"
    };
    (V2_BASE_URL_ENV) => {
        "SUBROUTER2_BASE_URL"
    };
    (V2_AUTH_TOKEN) => {
        "subrouter2"
    };
    (V2_COST_LABELS_OFF_ENV) => {
        "SUBROUTER2_COST_LABELS"
    };
    (SESSION_HEADER_LOWER) => {
        "x-subrouter-session"
    };
    (ALTERNATE_HEADER_LOWER) => {
        "x-subrouter-alternate"
    };
}

/// The gateway's product word, as its own names spell it.
const WORD: &str = wire!(WORD);

/// The request header carrying a call's priority class (`interactive`, `background`, ...).
pub const PRIORITY_HEADER: &str = wire!(PRIORITY_HEADER);
/// [`PRIORITY_HEADER`] lowercase, as a header-line prefix compares it.
pub const PRIORITY_HEADER_LOWER: &str = wire!(PRIORITY_HEADER_LOWER);
/// The env var a launch reads the priority class from.
pub const PRIORITY_ENV: &str = wire!(PRIORITY_ENV);

/// The request header pinning one conversation to one upstream account.
pub const SESSION_HEADER: &str = wire!(SESSION_HEADER);
/// The env var naming that conversation's key.
pub const SESSION_KEY_ENV: &str = wire!(SESSION_KEY_ENV);
/// `1`: send [`SESSION_KEY_ENV`] as [`SESSION_HEADER`].
pub const SESSION_HEADER_ENV: &str = wire!(SESSION_HEADER_ENV);

/// The header line a Claude client sends a gateway server so it answers as Claude.
pub const AGENT_HEADER_LINE: &str = wire!(AGENT_HEADER_LINE);
/// The placeholder auth token a gateway server accepts (it holds the real logins).
pub const AUTH_TOKEN: &str = WORD;
/// The env var naming a gateway server's URL.
pub const URL_ENV: &str = wire!(URL_ENV);
/// Env vars of the gateway's own Claude launcher, passed through untouched.
pub const CLAUDE_ENV_PREFIX: &str = wire!(CLAUDE_ENV_PREFIX);
/// The env var overriding the gateway's state folder.
pub const STATE_DIR_ENV: &str = wire!(STATE_DIR_ENV);
/// The gateway's state folder under the home folder.
pub const STATE_DIR: &str = wire!(STATE_DIR);
/// Its server list, under the home folder.
pub const SERVERS_JSON: &str = wire!(SERVERS_JSON);
/// The prefix of the gateway CLI's own error lines.
pub const ERROR_PREFIX: &str = wire!(ERROR_PREFIX);
/// The gateway CLI's long program name (the short one is `sr`).
pub const PROGRAM: &str = WORD;
/// The gateway server's health path.
pub const HEALTH_PATH: &str = wire!(HEALTH_PATH);
/// [`SESSION_HEADER`] lowercase.
pub const SESSION_HEADER_LOWER: &str = wire!(SESSION_HEADER_LOWER);
/// The lowercase response header a gateway names the alternative a refused call has with.
pub const ALTERNATE_HEADER_LOWER: &str = wire!(ALTERNATE_HEADER_LOWER);
/// The persisted route kind of a gateway route, as routes saved before the neutral name read.
pub const LEGACY_ROUTE_KIND: &str = WORD;
/// The Codex `model_provider` id a gateway-routed Codex config names.
pub const CODEX_PROVIDER: &str = WORD;

/// The second-generation gateway's base-URL env var.
pub const V2_BASE_URL_ENV: &str = wire!(V2_BASE_URL_ENV);
/// Its placeholder auth token.
pub const V2_AUTH_TOKEN: &str = wire!(V2_AUTH_TOKEN);
/// Its cost-label opt-out env var.
pub const V2_COST_LABELS_OFF_ENV: &str = wire!(V2_COST_LABELS_OFF_ENV);

/// Whether `name` (a host name, a route label) names a gateway server.
pub fn names_gateway(name: &str) -> bool {
    name.to_ascii_lowercase().contains(WORD)
}

/// The team gateway server's addresses: a `claude` profile whose `ANTHROPIC_BASE_URL` is one of
/// them goes through the gateway.
pub const TEAM_SERVER_URLS: [&str; 3] = [
    "http://cmux-lawrences-mac-mini:31415",
    "http://cmux-lawrences-mac-mini.tail137216.ts.net:31415",
    "http://100.89.225.106:31415",
];

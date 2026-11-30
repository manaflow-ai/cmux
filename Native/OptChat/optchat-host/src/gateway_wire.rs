//! The account gateway's wire names, in one place: the headers, environment
//! variables and placeholder key the team's account gateway and its launchers
//! read. Their values are a contract with that gateway and with acpmux
//! (`gateway_session`, `gateway_priority`), so they change only together.

/// The gateway picks the upstream by client: a request it cannot identify as
/// Claude Code goes to the Codex backend (and fails there), so the request
/// says it is a Claude client. Other endpoints ignore the header.
pub const AGENT_HEADER: (&str, &str) = ("x-subrouter-agent", "claude");

/// The gateway's session header: a caller that names its conversation keeps
/// it on one subscription account, so its prompt cache keeps hitting.
pub const SESSION_HEADER: &str = "x-subrouter-session";

/// What a base URL gets when no key may go to it: a keyless gateway ignores
/// it, and a real key must not travel to a host the person did not name for it.
pub const PLACEHOLDER_KEY: &str = "subrouter";

/// The gateway launcher sends this as the session header: the gateway keeps
/// every process with one key on one sticky account, so fresh per-turn
/// Claude Code processes of one Chief share its prompt cache. Older launcher
/// builds ignore it.
pub const SESSION_KEY_ENV: &str = "SUBROUTER_SESSION_KEY";

/// `1`: acpmux sends [`SESSION_KEY_ENV`] as [`SESSION_HEADER`] itself
/// (acpmux `gateway_session`), so routes whose launcher ignores the key stay
/// sticky too. Turns and compactor nodes opt in; subagents (one long session
/// each) do not.
pub const SESSION_HEADER_ENV: &str = "SUBROUTER_SESSION_HEADER";

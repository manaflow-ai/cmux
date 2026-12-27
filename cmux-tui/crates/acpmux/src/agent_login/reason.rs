//! `error.data.reason` values of `_acpmux/agent_login/*`.

pub const UNSUPPORTED_AGENT: &str = "unsupported_agent";
/// A known agent that does not sign in this way here (Gemini's `start`,
/// Grok's `api_key`).
pub const UNSUPPORTED: &str = "unsupported";
pub const SHARED_MACHINE: &str = "shared_machine";
/// A Cloud machine whose record (`/etc/cmux/vm-kind`) has not come yet: it can be a team's
/// ([`Machine::shared`](super::Machine::shared)), so it is refused until the record says whose it is.
pub const OWNER_UNKNOWN: &str = "owner_unknown";
pub const BUSY: &str = "busy";
pub const CLI_MISSING: &str = "cli_missing";
pub const UPDATE_CLAUDE: &str = "update_claude";
pub const NO_URL: &str = "no_url";
pub const BAD_CODE: &str = "bad_code";
pub const EXPIRED: &str = "expired";
/// A device flow the account or its workspace does not allow (Codex: device code
/// authorization is off in ChatGPT Settings > Security, or a workspace owner has not allowed
/// it). Starting again does not help until it is turned on.
pub const DEVICE_AUTH_OFF: &str = "device_auth_off";
/// The provider's page declined the device sign-in.
pub const DENIED: &str = "denied";
pub const FAILED: &str = "failed";
pub const RECOVERY_MISMATCH: &str = "recovery_mismatch";
pub const UNKNOWN_LOGIN: &str = "unknown_login";
/// GitHub's `gh` is not on this machine (the agents' own CLIs answer [`CLI_MISSING`]).
pub const NOT_INSTALLED: &str = "not_installed";
/// `_acpmux/account/*` named an account this machine does not list.
pub const UNKNOWN_ACCOUNT: &str = "unknown_account";
/// A `sessionId` that names no chat here or on a peer.
pub const UNKNOWN_SESSION: &str = "unknown_session";
/// `start {agent: "<agent>@gateway"}` on a machine whose team cmux's gateway does not
/// serve for that agent ([`Machine::gateway_access`]).
pub const NO_GATEWAY: &str = "no_gateway";

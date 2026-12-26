//! cmux's own credentials: the variables no agent inherits from the daemon that starts it.
//!
//! Two daemons start agents, and both read this list: acpmux for a chat, cmux-tui-core for
//! `cmux agent start` in a terminal. A terminal a person opens keeps its environment.
//!
//! A daemon a command starts keeps that command's environment for its lifetime, and gives it to
//! every agent of every later chat. So a token exported once in a shell (`export CMUX_TOKEN=…`)
//! reached all of them. The names below are cmux's own; a person's keys for their agents
//! (`ANTHROPIC_API_KEY`, `GITHUB_TOKEN`, …) are not listed and pass as before.
//!
//! `cmux-tui`'s `credential_env_tests.rs` reads every source for credential-like names: a new one
//! is listed here, or allowed there with its reason, else that test fails.

/// Removed from each agent, whatever started its daemon. A profile, preset or session that sets
/// one of them on purpose still wins: its environment is applied after this removal.
pub const OWN_CREDENTIAL_ENV: &[&str] = &[
    // The account's token, under each name a cmux command reads.
    "CMUX_CLOUD_ACCESS_TOKEN",
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    "CMUX_VM_API_KEY",
    "CMUX_AGENT_HOME_TOKEN",
    "CMUX_SESSION_CLOUD_TOKEN",
    // Files that hold a credential: an agent needs neither the file nor where it is.
    "CMUX_AUTH_CREDENTIALS_FILE",
    "CMUX_CI_PROFILE_TOKEN_FILE",
    "CMUX_HOLDER_TOKEN_FILE",
    "CMUX_NEXT_VNC_DEBUG_CREDENTIALS_FILE",
    "CMUX_PROJECTION_CACHE_TOKEN_FILE",
    "CMUX_PROJECTION_SEED_TOKEN_FILE",
    "CMUX_TAILNET_AUTHKEY_FILE",
    // One machine's enrollment, and its credential afterwards (read from acpmux's own store).
    "CMUX_JOIN",
    "CMUX_JOIN_TOKEN",
    "CMUX_MACHINE_CREDENTIAL",
    "CMUX_MACHINE_PROVIDER_TOKEN",
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    // The Cloud bridge's token. The bridge itself keeps them (`agent/command.rs`).
    "CMUX_CLOUD_V2_TOKEN",
    "CMUX_CLOUD_V2_TOKEN_SEED",
    // The team forum's signing key: the daemon posts for its agents.
    "CMUX_FORUM_KEY",
    // A plan's token: only the agent of that plan gets one, from its session's own credential.
    "CMUX_GROK_PLAN_ACCESS_TOKEN",
    "CMUX_COPILOT_GITHUB_TOKEN",
    "CMUX_CLAUDE_TEAM_API_KEY",
    // Servers' and tools' secrets, never an agent's.
    "CMUX_PANE_APP_CREDENTIAL",
    "CMUX_PRO_KEY",
    "CMUX_PROJECTION_R2_ACCESS_KEY_ID",
    "CMUX_PROJECTION_R2_SECRET_ACCESS_KEY",
    "CMUX_PROJECTION_S3_ACCESS_KEY_ID",
    "CMUX_PROJECTION_S3_SECRET_ACCESS_KEY",
    "CMUX_PROJECTION_S3_SESSION_TOKEN",
    "CMUX_RD_SURFACE_EVAL_TOKEN",
    "CMUX_RELAY_HMAC_SECRET",
    "CMUX_RELAY_TICKET_KEY",
    "CMUX_UITEST_STACK_ACCESS_TOKEN",
    "CMUX_UITEST_STACK_REFRESH_TOKEN",
    "CMUX_WEBHOOK_SECRET",
    "CMUX_WORKFLOW_RUNNER_TOKEN",
];

/// Those of [`OWN_CREDENTIAL_ENV`] the daemon reads from its own environment, so a daemon a
/// command starts keeps them. Its agents still never get them.
pub const DAEMON_CREDENTIAL_ENV: &[&str] = &[
    // The embedded tailnet node's first sign-in (`tailnet/embedded.rs`).
    "CMUX_TAILNET_AUTHKEY_FILE",
    // The `cloud-v2` profile and its bridge (`discover.rs`).
    "CMUX_CLOUD_V2_TOKEN",
    // The hosted forum (`hub/forum_hosted.rs`, cmux-tui-core `forum_owner.rs`).
    "CMUX_FORUM_KEY",
    // The store of sessions in Cloud (cmux-session-cloud `config.rs`).
    "CMUX_SESSION_CLOUD_TOKEN",
];

/// What a daemon started by a command does not keep: all of [`OWN_CREDENTIAL_ENV`] it does not
/// read itself.
pub fn not_the_daemons() -> impl Iterator<Item = &'static str> {
    OWN_CREDENTIAL_ENV.iter().copied().filter(|name| !DAEMON_CREDENTIAL_ENV.contains(name))
}

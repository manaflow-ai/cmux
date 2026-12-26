//! The variables an agent is started without: cmux's own.
//!
//! acpmux reads the list for a chat, cmux-tui-core for `cmux agent start` in a terminal. A
//! terminal a person opens keeps its environment, and a person's keys for their agents
//! (`ANTHROPIC_API_KEY`, `GITHUB_TOKEN`, ...) are not listed.
//!
//! `cmux-tui`'s `credential_env_tests.rs` reads the sources for such names: a new one is listed
//! here, or allowed there with its reason, else that test fails.

/// Left out of every agent's environment. A profile, preset or session that sets one of them wins:
/// its environment is applied afterwards.
pub const NOT_FOR_AGENTS: &[&str] = &[
    // Read by cmux commands.
    "CMUX_CLOUD_ACCESS_TOKEN",
    "CMUX_CLOUD_SESSION_TOKEN",
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    "CMUX_VM_API_KEY",
    "CMUX_AGENT_HOME_TOKEN",
    "CMUX_SESSION_CLOUD_TOKEN",
    // Files cmux reads.
    "CMUX_AUTH_CREDENTIALS_FILE",
    "CMUX_CI_PROFILE_TOKEN_FILE",
    "CMUX_HOLDER_TOKEN_FILE",
    "CMUX_NEXT_COOKIE_BACKUP_KEY_FILE",
    "CMUX_NEXT_RD_DEBUG_TOKEN_FILE",
    "CMUX_NEXT_VNC_DEBUG_CREDENTIALS_FILE",
    "CMUX_PROJECTION_CACHE_TOKEN_FILE",
    "CMUX_PROJECTION_SEED_TOKEN_FILE",
    "CMUX_TAILNET_AUTHKEY_FILE",
    // Read when a machine joins.
    "CMUX_JOIN",
    "CMUX_JOIN_TOKEN",
    "CMUX_MACHINE_CREDENTIAL",
    "CMUX_MACHINE_PROVIDER_TOKEN",
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    // Read by the Cloud bridge, which acpmux starts with them (`agent/command.rs`). The seed is
    // set by `cmux move` on the bridge it starts itself, so no daemon has a use for it.
    "CMUX_CLOUD_V2_TOKEN",
    "CMUX_CLOUD_V2_TOKEN_SEED",
    // Read by the daemon, which posts for its agents.
    "CMUX_FORUM_KEY",
    // Set per session for the agent of that plan.
    "CMUX_GROK_PLAN_ACCESS_TOKEN",
    "CMUX_COPILOT_GITHUB_TOKEN",
    "CMUX_CLAUDE_TEAM_API_KEY",
    // Read by the app, servers and tools.
    "CMUX_GITHUB_CLONE_TOKEN",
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

/// Those of [`NOT_FOR_AGENTS`] the daemon reads from its own environment.
pub const READ_BY_DAEMON: &[&str] = &[
    // The embedded tailnet node's first sign-in (`tailnet/embedded.rs`).
    "CMUX_TAILNET_AUTHKEY_FILE",
    // The `cloud-v2` profile and its bridge (`discover.rs`).
    "CMUX_CLOUD_V2_TOKEN",
    // The hosted forum (`hub/forum_hosted.rs`, cmux-tui-core `forum_owner.rs`).
    "CMUX_FORUM_KEY",
    // The store of sessions in Cloud (cmux-session-cloud `config.rs`).
    "CMUX_SESSION_CLOUD_TOKEN",
];

/// The variables a daemon is started without: those of [`NOT_FOR_AGENTS`] it does not read.
pub fn not_for_daemon() -> impl Iterator<Item = &'static str> {
    NOT_FOR_AGENTS.iter().copied().filter(|name| !READ_BY_DAEMON.contains(name))
}

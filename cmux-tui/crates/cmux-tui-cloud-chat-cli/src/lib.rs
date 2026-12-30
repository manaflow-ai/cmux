//! Cloud chat start (`cmux cloud start-chat`), chat routing (`cmux chat`),
//! `cmux chat cd`, `cmux chat send`, `cmux vm new --wait`, and `cmux vm`
//! cleanup CLIs extracted from `cmux-tui` so they compile in parallel ahead
//! of the monolith with zero `ghostty-vt` / Zig, `cmux-tui-core`, or `acpmux`
//! dependency.

/// Environment variables carrying cmux credentials that no `cmux` child process should inherit.
/// Single shared owner used by both `cmux-tui::devices` and `cmux-tui-cloud-chat-cli` (`acp_command`).
pub const CREDENTIAL_ENV: &[&str] = &[
    // A join token (`cmux machine add`): one machine's enrollment.
    "CMUX_JOIN",
    // The account's bearer token.
    "CMUX_CLOUD_ACCESS_TOKEN",
    // Names a person's shell may export for the account's token (`cmux auth token`).
    "CMUX_ACCESS_TOKEN",
    "CMUX_API_TOKEN",
    "CMUX_TOKEN",
    // `cmux vm`'s API key: the VM commands read it, not acpmux.
    "CMUX_VM_API_KEY",
    // The machine provider's token: the app's own transport reads it and drops it at start.
    "CMUX_MACHINE_PROVIDER_TOKEN",
    // The debug sign-in's credentials file: the app's sign-in reads it, never a child.
    "CMUX_AUTH_CREDENTIALS_FILE",
    // The relay Worker's ticket key: a Worker secret, never a process's.
    "CMUX_RELAY_TICKET_KEY",
    // A workflow run's token: acpmux mints it for its runner, which needs no inherited one.
    "CMUX_WORKFLOW_RUNNER_TOKEN",
    // The machine provider's workspace grant, dropped with its token (config/ghostty_helper.rs).
    "CMUX_PROVIDER_WORKSPACE_AUTHORITY",
    // Other programs' secrets (the relay, a pane provider, weft): no cmux child reads them.
    "CMUX_RELAY_HMAC_SECRET",
    "CMUX_PANE_APP_CREDENTIAL",
    "WEFT_ADMIN_TOKEN",
    "WEFT_TICKET_SEED",
    // Cloud VM providers' credentials (the private pool tool's): `cmux vm` reads them in
    // its own process; no child this module starts makes a VM.
    "CLOUDSDK_AUTH_ACCESS_TOKEN",
    "GOOGLE_OAUTH_ACCESS_TOKEN",
    "FREESTYLE_API_KEY",
    // This machine's hub credential: acpmux reads it from its own store, never from the environment
    // (joined_model_plane.rs), so an inherited copy is only a leak.
    "CMUX_MACHINE_CREDENTIAL",
    // Automation secrets' example names (cli/automation_secret.rs): a value under them is a secret.
    "CMUX_PRO_KEY",
    "MODELS_CATALOG_TOKEN",
];

#[cfg(unix)]
pub mod chat_cd;
#[cfg(unix)]
pub mod chat_send;
#[cfg(unix)]
pub mod chat_start;
#[cfg(unix)]
pub mod cloud_start_chat;
#[cfg(unix)]
pub mod host;
#[cfg(unix)]
pub mod last_chat;
#[cfg(unix)]
pub mod vm_cleanup;
#[cfg(unix)]
pub mod vm_ready;
pub mod vm_words;

#[cfg(all(unix, test))]
pub(crate) mod test_exec;

#[cfg(unix)]
pub use host::{
    AuthRoute, ChatReadCommand, ExecAnswer, GlobalArgs, HostHooks, OutputMode, StartMarks,
    TurnBegin, TurnOutcome, UsageError, install_host,
};

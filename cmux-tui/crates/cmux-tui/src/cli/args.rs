use std::path::PathBuf;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum OutputMode {
    #[default]
    Human,
    Json,
    JsonLines,
    Quiet,
}

#[derive(Clone, Debug, Default)]
pub(crate) struct GlobalArgs {
    pub socket: Option<PathBuf>,
    pub session: Option<String>,
    pub machine: Option<String>,
    /// The cmux app's control socket, for the scopes the app owns.
    pub app_socket: Option<PathBuf>,
    /// A GUI chat's daemon socket, read from its selected app and pinned for this call.
    pub paired_daemon_socket: Option<PathBuf>,
    /// `--idempotency-key`: the key a failed mutation printed, reused so a
    /// retry cannot apply the change twice.
    pub idempotency_key: Option<String>,
    /// `--all-sessions`: a list runs on every local session (cli/federation.rs).
    pub all_sessions: bool,
    pub output: OutputMode,
}

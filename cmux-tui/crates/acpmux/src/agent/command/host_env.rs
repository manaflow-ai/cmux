use tokio::process::Command;

/// Start a remote-origin harness with operating-system identity and locale,
/// then layer the common login allowlist and its explicit profile/session
/// values. Unrelated tokens, SSH_AUTH_SOCK, and ambient CMUX_* never enter.
pub(super) fn apply_remote_base(cmd: &mut Command) {
    cmd.env_clear().envs(host_environment());
}

/// Fixed non-secret process base for a remote harness and for the durable
/// host that contains it. The host receives no profile/session authority;
/// the harness gets those values separately through `SpawnSpec`.
pub(crate) fn host_environment() -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
    std::env::vars_os().filter(|(key, _)| host_env_allowed(&key.to_string_lossy())).collect()
}

/// [`host_environment`]'s names.
pub(super) fn host_env_allowed(key: &str) -> bool {
    [
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "TMPDIR",
        "LANG",
        "LANGUAGE",
        "LC_ALL",
        "LC_COLLATE",
        "LC_CTYPE",
        "LC_MESSAGES",
        "LC_MONETARY",
        "LC_NUMERIC",
        "LC_TIME",
        "TERM",
        "COLORTERM",
        "TZ",
        // The QoS opt-out (`qos.rs`), so a daemon started with it starts
        // its hosts unclamped too.
        "ACPMUX_QOS",
        // This daemon's cloud build space (cmux-build-space): the `cmux` a harness runs
        // calls cmux Cloud in this build's space, never nightly's. A build tag, no secret.
        "CMUX_BUILD_SPACE",
        // Windows process startup and temporary-directory basics.
        "SYSTEMROOT",
        "WINDIR",
        "COMSPEC",
        "PATHEXT",
        "TEMP",
        "TMP",
        "USERPROFILE",
    ]
    .iter()
    .any(|allowed| key.eq_ignore_ascii_case(allowed))
}

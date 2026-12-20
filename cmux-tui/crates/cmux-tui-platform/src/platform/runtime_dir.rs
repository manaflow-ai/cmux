//! Per-user runtime-directory naming shared between the full daemon platform
//! module and lean callers such as `browser_host_socket`.

#[cfg(unix)]
use std::path::PathBuf;

/// Environment variable naming the runtime scope: the app launcher sets it on
/// an owner whose HOME is not the account's own (a second, isolated app of
/// the same user), so that owner's sockets and locks live in their own
/// directory instead of the one every other app of the user shares. Unset,
/// empty or malformed: the unscoped, historical directories.
pub const RUNTIME_SCOPE_ENV: &str = "CMUX_TUI_RUNTIME_SCOPE";

/// The runtime scope of this process (`CMUX_TUI_RUNTIME_SCOPE`), if valid.
pub fn runtime_scope() -> Option<String> {
    let value = std::env::var(RUNTIME_SCOPE_ENV).ok()?;
    valid_runtime_scope(&value).then_some(value)
}

/// A scope is 1 to 16 lowercase hex digits, so it is one short path component.
pub fn valid_runtime_scope(scope: &str) -> bool {
    (1..=16).contains(&scope.len())
        && scope.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// The `cmux-tui-<uid>` directory name, with `-<scope>` for a scoped owner.
#[cfg(any(unix, feature = "full"))]
pub(crate) fn runtime_component(scope: Option<&str>) -> String {
    match scope.filter(|scope| valid_runtime_scope(scope)) {
        Some(scope) => format!("{}-{scope}", user_id_component()),
        None => user_id_component(),
    }
}

/// Short, user-private runtime directory used when the preferred runtime
/// directory would make a Unix-domain socket path too long for `sockaddr_un`.
///
/// Keep this path stable across frontends: clients must derive the same
/// fallback without first connecting to the server.
#[cfg(unix)]
pub fn fallback_runtime_dir() -> PathBuf {
    fallback_runtime_dir_scoped(runtime_scope().as_deref())
}

/// [`fallback_runtime_dir`] for an owner of the given runtime scope.
#[cfg(unix)]
pub fn fallback_runtime_dir_scoped(scope: Option<&str>) -> PathBuf {
    PathBuf::from("/tmp").join(format!("cmux-tui-{}", runtime_component(scope)))
}

#[cfg(unix)]
pub(crate) fn user_id_component() -> String {
    unsafe { libc::getuid() }.to_string()
}

#[cfg(all(windows, feature = "full"))]
pub(crate) fn user_id_component() -> String {
    std::env::var("USERNAME").unwrap_or_else(|_| "user".to_string())
}

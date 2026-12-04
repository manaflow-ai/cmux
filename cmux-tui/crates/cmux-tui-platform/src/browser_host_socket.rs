//! Where a client finds the browser host it must use: one rule for every
//! client (the `cmux` MCP server's `browser_repl_*` tools, `cmux-browser-host`'s
//! own CLI, acpmux's turn shots), so no client reaches another host than the
//! daemon it belongs to (CMUX-browser-host-route, 2026-12-04).
//!
//! A daemon with a browser host keeps the host's sockets in
//! `bh-<digest>/` beside its own socket ([`for_daemon`]); the app's provider
//! connects there, so only that host reaches the app's tabs. A client names
//! its daemon in `CMUX_TUI_SOCKET` (or `CMUX_MUX_SOCKET`). That variable may
//! be a link: a Chief's agents get `<chief home>/state/app-daemon.sock`, which
//! the app points at its daemon's socket (`ChiefAppLinks`), so the host is
//! derived from the link's target at each call and follows the app.
//!
//! Order: with a daemon named, its host, unless `CMUX_BROWSER_HOST_SOCKET`
//! names another host that is not a per-user default pin (the daemon's own
//! terminals name its host; a test harness names its own), or the daemon runs
//! none. Without a daemon, `CMUX_BROWSER_HOST_SOCKET`, else the per-user
//! default (`$XDG_RUNTIME_DIR/cmux/browser-host.sock`, else
//! `$TMPDIR/cmux-<uid>/browser-host.sock`) for a client outside cmux.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

/// The agent socket's file name.
pub const SOCKET_FILE: &str = "browser-host.sock";
/// The provider socket's file name, beside the agent socket.
pub const PROVIDER_SOCKET_FILE: &str = "browser-host-provider.sock";

/// The agent socket of the browser host of the daemon on `daemon_socket`:
/// `bh-<digest>/browser-host.sock` beside it (12 hex digits of the daemon
/// socket path's SHA-256), else under the fallback runtime dir
/// (`/tmp/cmux-tui-<uid>/`) when that path is too long for a Unix socket.
pub fn for_daemon(daemon_socket: &Path) -> PathBuf {
    use sha2::{Digest, Sha256};
    let digest = format!("{:x}", Sha256::digest(daemon_socket.as_os_str().as_encoded_bytes()));
    let leaf = format!("bh-{}", &digest[..12]);
    let beside = daemon_socket.parent().unwrap_or_else(|| Path::new("/tmp")).join(&leaf);
    #[cfg(unix)]
    if !cmux_unix_socket::fits(&beside.join(PROVIDER_SOCKET_FILE)) {
        return crate::platform::fallback_runtime_dir().join(leaf).join(SOCKET_FILE);
    }
    beside.join(SOCKET_FILE)
}

/// The daemon socket a client names, as the daemon itself spelled it: a
/// symlink is followed one level (a relative target against the link's
/// folder), never canonicalized, because the daemon derived its host from
/// the path it was given, not its real path (`/var` is `/private/var` on a
/// Mac). Anything else, a missing path included, is the path itself.
pub fn daemon_target(daemon_socket: &Path) -> PathBuf {
    let is_link = std::fs::symlink_metadata(daemon_socket).is_ok_and(|m| m.file_type().is_symlink());
    if !is_link {
        return daemon_socket.to_path_buf();
    }
    match std::fs::read_link(daemon_socket) {
        Ok(target) if target.is_absolute() => target,
        Ok(target) => daemon_socket.parent().unwrap_or_else(|| Path::new("/")).join(target),
        Err(_) => daemon_socket.to_path_buf(),
    }
}

/// Where the browser host a client should reach comes from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Source {
    /// `CMUX_BROWSER_HOST_SOCKET`.
    Named,
    /// The host of the daemon in `CMUX_TUI_SOCKET` / `CMUX_MUX_SOCKET`
    /// (that variable's value, before any link is followed).
    Daemon(PathBuf),
    /// The per-user default of a client outside cmux.
    Default,
}

/// The browser host's agent socket for a client whose environment is `env`.
pub fn resolve(env: impl Fn(&str) -> Option<OsString>) -> (PathBuf, Source) {
    let env = |name: &str| env(name).filter(|value| !value.is_empty());
    let named = env("CMUX_BROWSER_HOST_SOCKET").map(PathBuf::from);
    let daemon = env("CMUX_TUI_SOCKET").or_else(|| env("CMUX_MUX_SOCKET")).map(PathBuf::from);
    if let Some(daemon) = daemon {
        let host = for_daemon(&daemon_target(&daemon));
        // A per-user default host named beside a daemon is a pin another
        // environment left (acpmux's per-session pin, inherited by an acpmux
        // started inside a session): the daemon's host, which the app's
        // provider dials, wins whenever the daemon runs one. Any other named
        // host (a test harness's own, the daemon's own) stays the choice.
        match named {
            Some(named) if named != host && is_default_shaped(&named) && host.exists() => {
                return (host, Source::Daemon(daemon));
            }
            Some(named) => return (named, Source::Named),
            None => return (host, Source::Daemon(daemon)),
        }
    }
    if let Some(named) = named {
        return (named, Source::Named);
    }
    let base = match env("XDG_RUNTIME_DIR") {
        Some(dir) => PathBuf::from(dir).join("cmux"),
        None => std::env::temp_dir().join(user_dir()),
    };
    (base.join(SOCKET_FILE), Source::Default)
}

/// A path of the per-user default shape (`.../cmux-<uid>/browser-host.sock`
/// or `$XDG_RUNTIME_DIR/cmux/browser-host.sock`), as acpmux pins it.
fn is_default_shaped(path: &Path) -> bool {
    let folder = path.parent().and_then(Path::file_name).and_then(|n| n.to_str());
    path.file_name().is_some_and(|name| name == SOCKET_FILE)
        && folder.is_some_and(|folder| {
            folder == "cmux"
                || folder.strip_prefix("cmux-").is_some_and(|uid| {
                    !uid.is_empty() && uid.bytes().all(|b| b.is_ascii_digit())
                })
        })
}

/// [`resolve`] on this process's environment.
pub fn resolve_current() -> (PathBuf, Source) {
    resolve(|name| std::env::var_os(name))
}

/// `cmux-<uid>` (`cmux` where there are no uids).
fn user_dir() -> String {
    #[cfg(unix)]
    {
        // SAFETY: getuid(2) has no failure modes or memory effects.
        format!("cmux-{}", unsafe { libc::getuid() })
    }
    #[cfg(not(unix))]
    {
        "cmux".to_owned()
    }
}

#[cfg(all(test, unix))]
#[path = "browser_host_socket_tests.rs"]
mod tests;

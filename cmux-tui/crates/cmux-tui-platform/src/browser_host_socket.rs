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
//! none. A daemon named through a link (a Chief's) counts as running one also
//! before its host is up and while the link dangles (an app relaunch): the
//! client waits for it or says the app is gone ([`Source::Daemon`] with a
//! missing [`daemon_target`]), and never takes a stray pin with no app.
//! Without a daemon that serves a host, `CMUX_BROWSER_HOST_SOCKET`, else the
//! per-user default (`$XDG_RUNTIME_DIR/cmux/browser-host.sock`, else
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
const fn hex_nibble(n: u8) -> u8 {
    let n = n & 0x0f;
    if n < 10 { b'0'.saturating_add(n) } else { b'a'.saturating_add(n.saturating_sub(10)) }
}

pub fn for_daemon(daemon_socket: &Path) -> PathBuf {
    use sha2::{Digest, Sha256};
    let [b0, b1, b2, b3, b4, b5, ..]: [u8; 32] =
        Sha256::digest(daemon_socket.as_os_str().as_encoded_bytes()).into();
    let leaf_buf = [
        b'b',
        b'h',
        b'-',
        hex_nibble(b0 >> 4),
        hex_nibble(b0),
        hex_nibble(b1 >> 4),
        hex_nibble(b1),
        hex_nibble(b2 >> 4),
        hex_nibble(b2),
        hex_nibble(b3 >> 4),
        hex_nibble(b3),
        hex_nibble(b4 >> 4),
        hex_nibble(b4),
        hex_nibble(b5 >> 4),
        hex_nibble(b5),
    ];
    let leaf = std::str::from_utf8(&leaf_buf).unwrap_or("bh-");
    let mut beside = daemon_socket.parent().unwrap_or_else(|| Path::new("/tmp")).join(leaf);
    #[cfg(unix)]
    {
        beside.push(PROVIDER_SOCKET_FILE);
        if !cmux_unix_socket::fits(&beside) {
            return crate::platform::fallback_runtime_dir().join(leaf).join(SOCKET_FILE);
        }
        beside.set_file_name(SOCKET_FILE);
        beside
    }
    #[cfg(not(unix))]
    {
        beside.push(SOCKET_FILE);
        beside
    }
}

/// Follow `daemon_socket` one symlink level in a single `readlink` syscall, returning both
/// the resolved target and whether `daemon_socket` itself was a symlink.
fn resolve_daemon_target(daemon_socket: &Path) -> (PathBuf, bool) {
    match std::fs::read_link(daemon_socket) {
        Ok(target) if target.is_absolute() => (target, true),
        Ok(target) => (daemon_socket.parent().unwrap_or_else(|| Path::new("/")).join(target), true),
        Err(_) => (daemon_socket.to_path_buf(), false),
    }
}

/// The daemon socket a client names, as the daemon itself spelled it: a
/// symlink is followed one level (a relative target against the link's
/// folder), never canonicalized, because the daemon derived its host from
/// the path it was given, not its real path (`/var` is `/private/var` on a
/// Mac). Anything else, a missing path included, is the path itself.
pub fn daemon_target(daemon_socket: &Path) -> PathBuf {
    resolve_daemon_target(daemon_socket).0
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

/// An app-routed Chief follows that app through its daemon link.
/// A missing link means the app is restarting. A build chosen by the
/// CLI executable or a pin inherited from the launcher may be unrelated.
pub fn chief_daemon(env: impl Fn(&str) -> Option<OsString>) -> Option<PathBuf> {
    env("CMUX_CHIEF_OWNER_SOCKET").filter(|v| !v.is_empty())?;
    let app = env("CMUX_APP_DAEMON_SOCKET").filter(|v| !v.is_empty())?;
    let daemon =
        env("CMUX_TUI_SOCKET").filter(|v| !v.is_empty()).or_else(|| env("CMUX_MUX_SOCKET"))?;
    (app == daemon).then(|| PathBuf::from(app))
}

/// The browser host's agent socket for a client whose environment is `env`.
pub fn resolve(env: impl Fn(&str) -> Option<OsString>) -> (PathBuf, Source) {
    let env = |name: &str| env(name).filter(|value| !value.is_empty());
    if let Some(daemon) = chief_daemon(env) {
        return (for_daemon(&daemon_target(&daemon)), Source::Daemon(daemon));
    }
    let named = env("CMUX_BROWSER_HOST_SOCKET").map(PathBuf::from);
    let daemon = env("CMUX_TUI_SOCKET").or_else(|| env("CMUX_MUX_SOCKET")).map(PathBuf::from);
    if let Some(daemon) = daemon {
        let (target, link) = resolve_daemon_target(&daemon);
        let host = for_daemon(&target);
        // The daemon serves this host: its socket is there, or the daemon is
        // named through a link (a Chief's `state/app-daemon.sock`), whose app
        // runs one (up soon, or the link dangles while the app relaunches).
        let serves = link || host.exists();
        // A per-user default host named beside a daemon is a pin another
        // environment left (acpmux's per-session pin, inherited by an acpmux
        // started inside a session): the daemon's host, which the app's
        // provider dials, wins whenever the daemon serves one. Any other named
        // host (a test harness's own, the daemon's own) stays the choice.
        match named {
            Some(named) if named != host && is_default_shaped(&named, &env) && serves => {
                return (host, Source::Daemon(daemon));
            }
            Some(named) => return (named, Source::Named),
            None if serves => return (host, Source::Daemon(daemon)),
            // A daemon with no browser host (none installed beside it): the
            // per-user default below, as before.
            None => {}
        }
    }
    if let Some(named) = named {
        return (named, Source::Named);
    }
    let base = match env("XDG_RUNTIME_DIR") {
        Some(dir) => xdg_folder(&dir),
        None => std::env::temp_dir().join(user_dir()),
    };
    (base.join(SOCKET_FILE), Source::Default)
}

/// A path of the per-user default shape, as acpmux pins it: this user's
/// `<any tmp>/cmux-<uid>/browser-host.sock` (a session's `TMPDIR` differs from
/// this one's), or `$XDG_RUNTIME_DIR/cmux/browser-host.sock`.
fn is_default_shaped(path: &Path, env: &impl Fn(&str) -> Option<OsString>) -> bool {
    if path.file_name().is_none_or(|name| name != SOCKET_FILE) {
        return false;
    }
    let Some(folder) = path.parent() else { return false };
    if folder.file_name().and_then(|n| n.to_str()) == Some(user_dir()) {
        return true;
    }
    env("XDG_RUNTIME_DIR").is_some_and(|dir| folder == xdg_folder(&dir))
}

/// Whether `path` has the per-user default's shape in this process's
/// environment: a pin acpmux or an old environment left, which no app's
/// provider dials.
pub fn is_default_shaped_current(path: &Path) -> bool {
    is_default_shaped(path, &|name: &str| std::env::var_os(name).filter(|v| !v.is_empty()))
}

/// The per-user default's folder under `$XDG_RUNTIME_DIR`.
fn xdg_folder(runtime_dir: &std::ffi::OsStr) -> PathBuf {
    Path::new(runtime_dir).join("cmux")
}

/// [`resolve`] on this process's environment.
pub fn resolve_current() -> (PathBuf, Source) {
    resolve(|name| std::env::var_os(name))
}

/// `cmux-<uid>` (`cmux` where there are no uids).
fn user_dir() -> &'static str {
    #[cfg(unix)]
    {
        static DIR: std::sync::OnceLock<String> = std::sync::OnceLock::new();
        DIR.get_or_init(|| {
            // SAFETY: getuid(2) has no failure modes or memory effects.
            format!("cmux-{}", unsafe { libc::getuid() })
        })
        .as_str()
    }
    #[cfg(not(unix))]
    {
        "cmux"
    }
}

#[cfg(all(test, unix))]
#[path = "browser_host_socket_tests.rs"]
mod tests;

use anyhow::Result;
use std::path::{Path, PathBuf};

use super::env_path;
#[cfg(any(test, feature = "test-support"))]
use super::seams;
#[cfg(any(test, feature = "test-support"))]
use super::test_home;

static HOME_OVERRIDE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();

/// Set the state directory for this process, below `ACPMUX_HOME` in
/// precedence. A host binary uses it to keep a tagged build's daemon apart
/// from the user's (`cmux acp` under `CMUX_TAG`). Set once, before `home()`.
pub fn set_home_override(path: PathBuf) {
    let _ = HOME_OVERRIDE.set(path);
}

pub fn home() -> PathBuf {
    // A value that is not UTF-8 is ignored, as before (`std::env::var`).
    if let Some(v) = env_path("ACPMUX_HOME").and_then(|v| v.into_string().ok()) {
        return PathBuf::from(v);
    }
    if let Some(path) = HOME_OVERRIDE.get() {
        return path.clone();
    }
    #[cfg(any(test, feature = "test-support"))]
    return test_home().to_path_buf();
    #[cfg(not(any(test, feature = "test-support")))]
    default_home()
}

/// The daemon's panic log, `$ACPMUX_HOME/panics.jsonl` (cmux-panic-log):
/// a panic in a request task ends only that task and used to leave just
/// two lines in `daemon.log` (the 2026-10-14 sort panic). The cmux-next
/// app sends new lines to Sentry.
pub fn panic_log_path() -> std::path::PathBuf {
    home().join("panics.jsonl")
}

/// The default state directory, with no ACPMUX_HOME and no override: the
/// person's own daemon home (a hand, which runs its own daemon, protects it).
pub fn default_home() -> PathBuf {
    // Callers that need the shared daemon's state must use a fixture in tests too.
    #[cfg(any(test, feature = "test-support"))]
    return default_home_in(test_home());
    #[cfg(not(any(test, feature = "test-support")))]
    resolve_supervised_home(&dirs::home_dir().unwrap_or_else(|| PathBuf::from(".")))
}

/// `<account_home>/.acpmux`, or the real directory it links to when it is a symlink to the
/// person's own supervised home (`<account_home>/.acpmux-supervised/<name>`, what a supervised
/// daemon's `ACPMUX_HOME` names). The private-state directory opens with O_NOFOLLOW and the
/// consent check refuses redirection, so both must see the real path. A link anywhere else is
/// returned unresolved and keeps being refused.
pub fn resolve_supervised_home(account_home: &Path) -> PathBuf {
    let link = default_home_in(account_home);
    let is_link = |p: &Path| std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink());
    if !is_link(&link) {
        return link;
    }
    let supervised = account_home.join(".acpmux-supervised");
    if is_link(&supervised) {
        return link;
    }
    let (Ok(real), Ok(account)) =
        (std::fs::canonicalize(&link), std::fs::canonicalize(account_home))
    else {
        return link;
    };
    if real.parent() == Some(account.join(".acpmux-supervised").as_path()) && real.is_dir() {
        real
    } else {
        link
    }
}

/// [`default_home`] for the OS account whose home folder is `account_home`.
pub fn default_home_in(account_home: &Path) -> PathBuf {
    cmux_agent_pane_policy::build_identity::BuildIdentity::new(None, None).acpmux_home(account_home)
}

/// Whether a command may start a daemon in `home`, given this process's `ACPMUX_HOME` and
/// `ACPMUX_SOCKET` (`explicit_home`, `configured_socket`) and `home`'s own socket
/// (`own_socket`, [`socket_path_for`] with no configured path). `None` when it may, else why
/// not. A daemon's lock and socket always come from one home:
///
/// - A missing home is created only when it is the default one or this build's own
///   ([`set_home_override`]). Any other missing `ACPMUX_HOME` is most likely a test's removed
///   temporary folder: recreating it started a second daemon beside one still running on the
///   deleted files (2026-10-29).
/// - `ACPMUX_SOCKET` pairs only with an explicit `ACPMUX_HOME`, as in the app
///   (`AcpmuxEnvironment.swift`). Without one, a socket that is not the home's own names
///   another home's daemon: a start here would take this home's lock for that socket, and the
///   command waited out the whole handover budget on a lock another daemon held.
pub fn autostart_refusal(
    home: &Path,
    explicit_home: bool,
    configured_socket: Option<&Path>,
    own_socket: &Path,
) -> Option<String> {
    let built_in =
        home == default_home() || HOME_OVERRIDE.get().is_some_and(|own| own.as_path() == home);
    if !built_in && std::fs::symlink_metadata(home).is_err() {
        return Some(format!(
            "the acpmux home {} does not exist, and acpmux never creates a missing ACPMUX_HOME to start a daemon there (a removed test folder looks the same); create it, or unset ACPMUX_HOME",
            home.display()
        ));
    }
    match configured_socket {
        Some(socket) if !explicit_home && socket != own_socket => Some(format!(
            "no acpmux daemon answers at {} (ACPMUX_SOCKET), and it is not the socket of this command's home {} ({}): acpmux starts a daemon only where its lock and socket share one home; set ACPMUX_HOME to that daemon's home, or unset ACPMUX_SOCKET",
            socket.display(),
            home.display(),
            own_socket.display()
        )),
        _ => None,
    }
}

/// Set once this daemon's home is gone (`daemon/home_watch.rs`); never cleared.
// 0: present, 1: the home or lock was lost, 2: only the socket was lost. A
// socket disappearing still fences writes, but the home remains ours, so the
// shutdown may safely end hosts whose records were not adopted yet.
static HOME_LOST: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// This daemon's home was removed or replaced: from now on it makes no folder and creates or
/// opens no state file for writing under that path, which may be another daemon's home now.
pub fn mark_home_lost() {
    HOME_LOST.store(1, std::sync::atomic::Ordering::SeqCst);
}

/// Mark only the bound socket as lost. The state fence is still active, but
/// the home and its host records remain this daemon's, so shutdown can clean
/// up an unadopted host.
pub fn mark_socket_lost() {
    let _ = HOME_LOST.compare_exchange(
        0,
        2,
        std::sync::atomic::Ordering::SeqCst,
        std::sync::atomic::Ordering::SeqCst,
    );
}

/// Whether the home or socket is lost, including an identity change awaiting event delivery.
pub fn home_lost() -> bool {
    HOME_LOST.load(std::sync::atomic::Ordering::SeqCst) != 0
}

/// Whether the home or lock itself was lost. A socket-only loss leaves the
/// host records owned by this daemon and may be cleaned during shutdown.
pub fn home_path_lost() -> bool {
    HOME_LOST.load(std::sync::atomic::Ordering::SeqCst) == 1
}

/// The home this daemon holds, as the folder it locked: its device and inode (`daemon.rs`).
static HELD_HOME: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();

/// The device and inode of `path` itself (never a link's target).
#[cfg(unix)]
fn folder_identity(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::symlink_metadata(path).ok().map(|m| (m.dev(), m.ino()))
}

/// Windows: the folder's file id, its volume serial and file index (never a link's target).
#[cfg(windows)]
fn folder_identity(path: &Path) -> Option<(u64, u64)> {
    crate::owner_only::file_id(path).ok()
}

#[cfg(not(any(unix, windows)))]
fn folder_identity(_path: &Path) -> Option<(u64, u64)> {
    None
}

/// Records [`home`] as the folder this daemon holds, once it holds its lock. A process that
/// never calls it (a CLI command) checks no identity.
pub fn hold_home() {
    let home = home();
    if let Some(identity) = folder_identity(&home) {
        let _ = HELD_HOME.set(identity);
    }
    if let Ok(Some(dir)) = crate::artifacts_fs::Dir::open(&home, Path::new("")) {
        let _ = HELD_HOME_DIR.set(dir);
    }
}

/// The held home ([`hold_home`]) as the open folder, not its path.
static HELD_HOME_DIR: std::sync::OnceLock<crate::artifacts_fs::Dir> = std::sync::OnceLock::new();

/// The held home as the folder this daemon locked, with `path` relative to it: a write made
/// through it ([`crate::artifacts_fs::Dir::write`]) lands in that folder wherever it is now, so a
/// home replaced after [`refuse_lost_home`] passed and before the write never gets it (the
/// window that check leaves open by path). `None`: this process holds no home (a CLI command)
/// or `path` is not under it; such a write goes by path.
pub fn held_home_dir(path: &Path) -> Option<(&'static crate::artifacts_fs::Dir, PathBuf)> {
    let dir = HELD_HOME_DIR.get()?;
    let relative = path.strip_prefix(home()).ok()?;
    Some((dir, relative.to_path_buf()))
}

/// Whether the held home ([`hold_home`]) is gone or another folder now: read from the folder
/// itself, so it does not wait for the home watch to hear of it.
fn held_home_replaced(home: &Path) -> bool {
    HELD_HOME.get().is_some_and(|held| folder_identity(home) != Some(*held))
}

/// Refuses a write under a lost home: one [`mark_home_lost`] marked, or one no longer the folder
/// this daemon holds ([`hold_home`]), which it then marks. Every write under the home goes
/// through it, so a write after the home was replaced never lands in the replacement, however
/// late the home watch hears of it; a shutdown's last saves never make a removed home again.
/// A replacement between this check and the write itself is not ruled out (by path, POSIX has
/// no write-if-same-folder).
pub fn refuse_lost_home(path: &Path) -> Result<()> {
    let home = home();
    if !path.starts_with(&home) {
        return Ok(());
    }
    if !home_path_lost() && held_home_replaced(&home) {
        mark_home_lost();
    }
    let checked = if home_lost() {
        Err(anyhow::anyhow!(
            "the acpmux home {} is gone; {} is not written",
            home.display(),
            path.display()
        ))
    } else {
        Ok(())
    };
    #[cfg(any(test, feature = "test-support"))]
    seams::checked(path, checked.is_ok());
    checked
}

//! Binding the daemon's Unix socket owner-only, and who may connect to it.

use super::*;

/// Bind the daemon socket (mode 0600), refusing to steal a live one.
#[cfg(unix)]
pub async fn bind_unix(path: &std::path::Path) -> Result<UnixListener> {
    bind_unix_with(path, |_| false).await
}

/// The daemon's own bind of its socket, holding this home's lock. A connect that succeeds is no
/// other daemon when the process listening behind it is one `ours_or_gone` names (this process,
/// the daemon it took over from, or a process that no longer runs): that socket is replaced.
/// Any other listener is refused as [`bind_unix`] refuses it.
#[cfg(unix)]
pub(crate) async fn bind_daemon_unix(
    path: &std::path::Path,
    ours_or_gone: fn(u32) -> bool,
) -> Result<UnixListener> {
    bind_unix_with(path, ours_or_gone).await
}

#[cfg(unix)]
async fn bind_unix_with(
    path: &std::path::Path,
    replaceable: fn(u32) -> bool,
) -> Result<UnixListener> {
    crate::config::refuse_lost_home(&crate::config::home())?;
    // A configured path longer than sun_path fails here with the path and
    // the limit, never as a bare bind error.
    cmux_unix_socket::check_path(path)?;
    anyhow::ensure!(
        !path.components().any(|c| matches!(c, std::path::Component::ParentDir)),
        "refusing socket path {}: parent directory traversal (..) is not allowed",
        path.display()
    );
    if let Some(parent) = path.parent() {
        // Owner-only when created here, like the /tmp fallback directory; acpmux's own directory
        // that already exists wider is narrowed to it too ([`tighten_socket_dir`]).
        crate::home_fs::create_dir_all(parent, 0o700)?;
        tighten_socket_dir(parent)?;
    }
    if path.exists() {
        // Refuse to steal a live socket.
        if let Ok(stream) = tokio::net::UnixStream::connect(path).await {
            // The process that called listen on it, whichever process holds a copy now.
            let pid = stream.peer_cred().ok().and_then(|c| c.pid());
            drop(stream);
            match pid.and_then(|p| u32::try_from(p).ok()) {
                Some(pid) if replaceable(pid) => tracing::warn!(
                    pid,
                    "{} answers from a listener that is no other daemon; replacing it",
                    path.display()
                ),
                _ => anyhow::bail!("another acpmux daemon owns {}", path.display()),
            }
        }
        // A failed connect is not a dead socket: a live daemon whose accept queue is full
        // refuses it too. Only the holder of the lock that serves it may remove it.
        if let Some(pid) = crate::daemon::socket_held_by_other(path) {
            anyhow::bail!(
                "the acpmux daemon pid {pid} holds the lock that serves {}; leaving its socket in place",
                path.display()
            );
        }
        crate::config::refuse_lost_home(&crate::config::home())?;
        crate::home_fs::remove_file(path)?;
    }
    crate::config::refuse_lost_home(&crate::config::home())?;
    let listener = bind_owner_only(path)?;
    tracing::info!("listening on {}", path.display());
    Ok(listener)
}

/// Only for a validated listener handed to a daemon that now holds the lock. Install a
/// fresh listener without unlinking the live socket first. Never relabel a shared file
/// descriptor with this daemon's credentials. A path too long to stage keeps its old queue.
#[cfg(unix)]
pub(crate) fn replace_daemon_unix(path: &std::path::Path) -> Result<Option<Staged>> {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    crate::config::refuse_lost_home(&crate::config::home())?;
    if let Some(pid) = crate::daemon::socket_held_by_other(path) {
        anyhow::bail!("another daemon (pid {pid}) holds the lock for {}", path.display());
    }
    let old = std::fs::symlink_metadata(path)?;
    // SAFETY: geteuid has no preconditions.
    let uid = unsafe { libc::geteuid() };
    anyhow::ensure!(
        old.file_type().is_socket() && old.uid() == uid,
        "{} is not this user's socket",
        path.display()
    );
    stage(path, Some((old.dev(), old.ino())))
}

/// Binds `path` so nobody but this user can ever connect, without touching the process umask:
/// the umask is process-wide, so setting it for one bind made a folder another thread created
/// meanwhile 0600, which nothing can enter (two hub_carrier pipe tests failed with "bind
/// .../acpmux.sock: Permission denied" that way). The socket is bound inside a fresh 0700
/// folder next to `path`, made 0600 there and renamed into place; a bound socket keeps working
/// under its new name. A staging path too long for `sun_path` binds in place, where the 0600
/// chmod follows at once and the peer check at accept ([`peer_uid_allowed`]) holds meanwhile.
#[cfg(unix)]
fn bind_owner_only(path: &std::path::Path) -> Result<UnixListener> {
    use std::os::unix::fs::PermissionsExt;
    if let Some(stage) = stage(path, None)? {
        return stage.publish();
    }
    let listener = UnixListener::bind(path).with_context(|| format!("bind {}", path.display()))?;
    crate::home_fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

/// A private folder for staging the listener and verifying a handover before publication.
pub(crate) struct Staged {
    dir: PathBuf,
    path: PathBuf,
    replacing: Option<(u64, u64)>,
}

impl Drop for Staged {
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_file(self.dir.join("s"));
        let _ = crate::home_fs::remove_file(self.probe());
        let _ = crate::home_fs::remove_dir(&self.dir);
    }
}

impl Staged {
    pub(crate) fn probe(&self) -> PathBuf {
        self.dir.join("p")
    }

    pub(crate) fn publish(self) -> Result<UnixListener> {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let staged = self.dir.join("s");
        let listener =
            UnixListener::bind(&staged).with_context(|| format!("bind {}", self.path.display()))?;
        crate::home_fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o600))?;
        if let Some(id) = self.replacing {
            let current = std::fs::symlink_metadata(&self.path)?;
            anyhow::ensure!(
                (current.dev(), current.ino()) == id,
                "{} changed during handover",
                self.path.display()
            );
        }
        crate::home_fs::rename(&staged, &self.path)
            .with_context(|| format!("move the socket to {}", self.path.display()))?;
        Ok(listener)
    }
}

/// `None` for a socket with no room to stage it. A replacement must never unlink the
/// original before the new listener is ready or overwrite a changed path.
#[cfg(unix)]
fn stage(path: &std::path::Path, replacing: Option<(u64, u64)>) -> Result<Option<Staged>> {
    use std::os::unix::fs::PermissionsExt;
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let parent = path.parent().filter(|p| !p.as_os_str().is_empty());
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let stage = parent.map(|p| p.join(format!(".b{:x}{n:x}", std::process::id())));
    let Some(stage) = stage.filter(|s| cmux_unix_socket::fits(&s.join("s"))) else {
        return Ok(None);
    };
    crate::home_fs::create_dir(&stage, 0o700)
        .with_context(|| format!("create {}", stage.display()))?;
    let staged = Staged { dir: stage, path: path.to_owned(), replacing };
    // A umask set elsewhere can leave the folder without its search bit.
    crate::home_fs::set_permissions(&staged.dir, std::fs::Permissions::from_mode(0o700))?;
    Ok(Some(staged))
}

/// Narrows `dir`, the daemon socket's directory, to 0700 when it is acpmux's own (its home, or a
/// directory named `acpmux...` such as the `/tmp/acpmux-UID` fallback) and this user owns it:
/// `create_dir_all` leaves a directory that already exists as it was. Fails closed when `dir` is
/// a symlink, non-directory, or owned by another user so [`bind_unix_with`] never stages or binds
/// a socket inside an untrusted directory. A directory the person named with `ACPMUX_SOCKET`
/// (their home, a project) is never changed; the socket's own mode and the peer check at accept
/// ([`peer_uid_allowed`]) hold there.
#[cfg(unix)]
pub(super) fn tighten_socket_dir(dir: &std::path::Path) -> Result<()> {
    // SAFETY: geteuid has no preconditions and cannot fail.
    let own = unsafe { libc::geteuid() };
    tighten_socket_dir_for_uid(dir, own)
}

#[cfg(unix)]
fn normalize_socket_dir(path: &std::path::Path) -> PathBuf {
    let abs = if path.is_relative() {
        std::env::current_dir().map(|cwd| cwd.join(path)).unwrap_or_else(|_| path.to_path_buf())
    } else {
        path.to_path_buf()
    };
    abs.components().collect()
}

#[cfg(unix)]
pub(super) fn tighten_socket_dir_for_uid(dir: &std::path::Path, own: u32) -> Result<()> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    anyhow::ensure!(
        !dir.components().any(|c| matches!(c, std::path::Component::ParentDir)),
        "refusing socket directory {}: parent directory traversal (..) is not allowed",
        dir.display()
    );
    if dir.as_os_str().is_empty() {
        return Ok(());
    }
    let dir = normalize_socket_dir(dir);
    let home = normalize_socket_dir(&crate::config::home());
    let ours = dir == home
        || dir.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("acpmux"));
    if !ours {
        return Ok(());
    }
    let opened = crate::home_fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&dir)
        .map_err(|err| {
            if matches!(err.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR)) {
                anyhow::anyhow!(
                    "refusing socket directory {}: expected a real directory, not a symlink or non-directory ({err})",
                    dir.display()
                )
            } else {
                anyhow::Error::new(err)
                    .context(format!("open socket directory {}", dir.display()))
            }
        })?;
    let meta =
        opened.metadata().with_context(|| format!("inspect socket directory {}", dir.display()))?;
    anyhow::ensure!(
        meta.is_dir(),
        "refusing socket directory {}: expected a real directory, not a symlink or non-directory",
        dir.display()
    );
    anyhow::ensure!(
        meta.uid() == own,
        "refusing socket directory {}: owned by uid {}, expected {}",
        dir.display(),
        meta.uid(),
        own
    );
    if meta.mode() & 0o077 != 0 {
        let mode = meta.mode() & 0o700;
        opened
            .set_permissions(std::fs::Permissions::from_mode(mode))
            .with_context(|| format!("narrow {} to owner-only", dir.display()))?;
    }
    Ok(())
}

/// The uid of a unix socket's peer, for every uid check outside the daemon accept (which reads
/// its pid too): tokio's `peer_cred`, else [`peer_uid`]'s `getpeereid`. On macOS `peer_cred` asks
/// `LOCAL_PEEREPID` as well, which fails `ENOTCONN` once the peer closed its end, and that failed
/// the uid with it (#65889 fixed the daemon accept; this is the same read at the carrier socket,
/// the share-host channel, machine routes, and the hub carrier pipe).
#[cfg(unix)]
pub(crate) fn stream_peer_uid(stream: &tokio::net::UnixStream) -> Option<u32> {
    use std::os::fd::AsRawFd;
    stream.peer_cred().ok().map(|c| c.uid()).or_else(|| peer_uid(stream.as_raw_fd()))
}

/// The uid of a unix socket's peer from `getpeereid` alone: what the peer check needs when the
/// fuller credential read (uid and pid together) fails on the pid. `None` when even that fails.
/// Linux reads uid and pid in one SO_PEERCRED answer, so there is nothing to fall back to.
#[cfg(all(unix, not(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))))]
pub(crate) fn peer_uid(_fd: std::os::fd::RawFd) -> Option<u32> {
    None
}

#[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
pub(crate) fn peer_uid(fd: std::os::fd::RawFd) -> Option<u32> {
    let mut uid: libc::uid_t = 0;
    let mut gid: libc::gid_t = 0;
    // SAFETY: fd is a live socket the caller holds; uid and gid are valid out-pointers.
    let rc = unsafe { libc::getpeereid(fd, &mut uid, &mut gid) };
    (rc == 0).then_some(uid)
}

/// Whether a unix socket peer with `uid` may talk to the daemon running as `own`: this user, or
/// root (the Cloud machine's provisioner, `daemon/provision.rs`; root opens a 0600 socket anyway).
/// A peer whose uid cannot be read is refused.
#[cfg(unix)]
pub(crate) fn peer_uid_allowed(uid: Option<u32>, own: u32) -> bool {
    uid.is_some_and(|uid| uid == own || uid == 0)
}
